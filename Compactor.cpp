#include "Compactor.h"

#include <qpdf/Buffer.hh>
#include <qpdf/Pl_Flate.hh>
#include <qpdf/QPDF.hh>
#include <qpdf/QPDFPageDocumentHelper.hh>
#include <qpdf/QPDFWriter.hh>

#include <cstring>
#include <functional>
#include <map>
#include <memory>
#include <string>
#include <string_view>
#include <vector>

namespace {

struct Reporter : QPDFWriter::ProgressReporter {
    bpf_progress_fn fn;
    void *ctx;
    Reporter(bpf_progress_fn f, void *c) : fn(f), ctx(c) {}
    void reportProgress(int percent) override {
        if (fn) fn(percent, ctx);
    }
};

// Embedded font programs, which PDFKit duplicates when it rewrites a document.
// Images are not merged: annotation appearances must keep their own objects,
// or editing one note could change another that shared its picture.
bool isMergeCandidate(QPDFObjectHandle &stream) {
    QPDFObjectHandle dict = stream.getDict();
    if (dict.hasKey("/Length1")) return true;  // FontFile / FontFile2
    QPDFObjectHandle subtype = dict.getKey("/Subtype");
    if (!subtype.isName()) return false;
    std::string s = subtype.getName();
    return s == "/Type1C" || s == "/CIDFontType0C" || s == "/OpenType";
}

// Dictionary text without /Length; equal descriptions plus equal raw bytes
// mean the two streams are interchangeable.
std::string describe(QPDFObjectHandle &stream) {
    QPDFObjectHandle dict = stream.getDict();
    std::string out;
    for (auto const &key : dict.getKeys()) {
        if (key == "/Length") continue;
        out += key;
        out += ' ';
        out += dict.getKey(key).unparse();
        out += '\n';
    }
    return out;
}

using Remap = std::map<QPDFObjGen, QPDFObjectHandle>;

void rewriteRefs(QPDFObjectHandle h, Remap const &remap) {
    if (h.isStream()) h = h.getDict();
    if (h.isDictionary()) {
        for (auto const &key : h.getKeys()) {
            QPDFObjectHandle v = h.getKey(key);
            if (v.isIndirect()) {
                auto it = remap.find(v.getObjGen());
                if (it != remap.end()) h.replaceKey(key, it->second);
            } else {
                rewriteRefs(v, remap);
            }
        }
    } else if (h.isArray()) {
        int n = h.getArrayNItems();
        for (int i = 0; i < n; ++i) {
            QPDFObjectHandle v = h.getArrayItem(i);
            if (v.isIndirect()) {
                auto it = remap.find(v.getObjGen());
                if (it != remap.end()) h.setArrayItem(i, it->second);
            } else {
                rewriteRefs(v, remap);
            }
        }
    }
}

size_t mergeDuplicateStreams(QPDF &pdf) {
    struct Entry {
        QPDFObjectHandle stream;
        std::string desc;
    };
    // Bucket by (hash, size); confirm byte equality before merging.
    std::map<std::pair<size_t, size_t>, std::vector<Entry>> seen;
    Remap remap;
    for (QPDFObjectHandle obj : pdf.getAllObjects()) {
        if (!obj.isStream() || !isMergeCandidate(obj)) continue;
        std::shared_ptr<Buffer> data = obj.getRawStreamData();
        std::string_view bytes(reinterpret_cast<char const *>(data->getBuffer()), data->getSize());
        std::string desc = describe(obj);
        auto key = std::make_pair(std::hash<std::string_view>{}(bytes) ^ std::hash<std::string>{}(desc),
                                  bytes.size());
        auto &bucket = seen[key];
        bool merged = false;
        for (auto &e : bucket) {
            if (e.desc != desc) continue;
            std::shared_ptr<Buffer> other = e.stream.getRawStreamData();
            if (other->getSize() == bytes.size() &&
                std::memcmp(other->getBuffer(), bytes.data(), bytes.size()) == 0) {
                remap[obj.getObjGen()] = e.stream;
                merged = true;
                break;
            }
        }
        if (!merged) bucket.push_back({obj, std::move(desc)});
    }
    if (remap.empty()) return 0;
    for (QPDFObjectHandle obj : pdf.getAllObjects()) rewriteRefs(obj, remap);
    rewriteRefs(pdf.getTrailer(), remap);
    return remap.size();
}

// PDFKit leaves xref entries for deleted objects marked in use at offset 0.
// Nothing references them and qpdf drops them; any other warning means the
// file needed repair, and then it is left alone.
bool onlyHarmlessWarnings(QPDF &pdf) {
    for (auto const &w : pdf.getWarnings())
        if (w.getMessageDetail() != "object has offset 0") return false;
    return true;
}

// Annotation count per page: notes and highlights must all survive.
std::vector<size_t> annotationCounts(QPDF &pdf) {
    std::vector<size_t> out;
    for (auto &page : QPDFPageDocumentHelper(pdf).getAllPages()) {
        QPDFObjectHandle annots = page.getObjectHandle().getKey("/Annots");
        out.push_back(annots.isArray() ? static_cast<size_t>(annots.getArrayNItems()) : 0);
    }
    return out;
}

void setErr(char *err, size_t errlen, std::string const &msg) {
    if (!err || !errlen) return;
    std::strncpy(err, msg.c_str(), errlen - 1);
    err[errlen - 1] = 0;
}

}  // namespace

extern "C" int bpf_compact_pdf(const char *src, const char *dst, bpf_progress_fn progress, void *ctx,
                               int *pages, char *err, size_t errlen) {
    try {
        QPDF pdf;
        pdf.setSuppressWarnings(true);
        pdf.processFile(src);
        std::vector<size_t> annots = annotationCounts(pdf);
        if (!onlyHarmlessWarnings(pdf)) {
            setErr(err, errlen, "source PDF has structural problems, left untouched");
            return 0;
        }
        size_t pageCount = annots.size();

        mergeDuplicateStreams(pdf);

        Pl_Flate::setCompressionLevel(6);  // 9 is ~3x slower for <0.2% smaller
        QPDFWriter w(pdf, dst);
        // Classic xref table, the layout PDFKit writes itself: Books appends its
        // next saves to this file, so keep it in the format PDFKit appends to.
        w.setObjectStreamMode(qpdf_o_disable);
        w.setCompressStreams(true);
        w.setDecodeLevel(qpdf_dl_generalized);
        w.setRecompressFlate(true);
        w.registerProgressReporter(std::make_shared<Reporter>(progress, ctx));
        w.write();
        if (!onlyHarmlessWarnings(pdf)) {
            setErr(err, errlen, "warnings while writing, result discarded");
            return 0;
        }

        QPDF check;
        check.setSuppressWarnings(true);
        check.processFile(dst);
        if (check.anyWarnings() || pageCount == 0 || annotationCounts(check) != annots) {
            setErr(err, errlen, "rewritten PDF failed verification");
            return 0;
        }
        if (pages) *pages = static_cast<int>(pageCount);
        return 1;
    } catch (std::exception &e) {
        setErr(err, errlen, e.what());
    } catch (...) {
        setErr(err, errlen, "unknown error");
    }
    return 0;
}
