#include "zmd.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define CHECK(cond)                                                               \
    do {                                                                          \
        if (!(cond)) {                                                            \
            fprintf(stderr, "CHECK failed at %s:%d: %s\n", __FILE__, __LINE__,    \
                    #cond);                                                       \
            abort();                                                              \
        }                                                                         \
    } while (0)

int main(void) {
    CHECK(zmd_abi_version() == ZMD_ABI_VERSION);
    printf("z-md C-ABI v%u (%s)\n", zmd_abi_version(), zmd_version());

    const char *md = "# Title\n\nHello **world**!\n";
    zmd_str_t html = zmd_to_html(md, strlen(md), false);
    const char *expected = "<h1>Title</h1>\n<p>Hello <strong>world</strong>!</p>\n";
    CHECK(html.ptr != NULL);
    CHECK(html.len == strlen(expected));
    CHECK(memcmp(html.ptr, expected, html.len) == 0);
    zmd_string_free(html);

    ZMdDocument *doc = zmd_parse(md, strlen(md));
    CHECK(doc != NULL);
    const ZMdNode *root = zmd_doc_root(doc);
    CHECK(zmd_node_kind(root) == ZMD_NODE_DOCUMENT);
    const ZMdNode *h1 = zmd_node_first_child(root);
    CHECK(h1 != NULL && zmd_node_kind(h1) == ZMD_NODE_HEADING);
    CHECK(zmd_node_heading_level(h1) == 1);
    zmd_str_t doc_html = zmd_doc_to_html(doc, false);
    CHECK(doc_html.ptr != NULL && doc_html.len == strlen(expected));
    CHECK(memcmp(doc_html.ptr, expected, doc_html.len) == 0);
    zmd_string_free(doc_html);
    zmd_free(doc);

    /* FFI boundary hardening: NULL vs empty distinction, ZMD_NODE_INVALID, and diagnostics */
    CHECK(zmd_node_kind(NULL) == ZMD_NODE_INVALID);
    CHECK(zmd_parse(NULL, 10) == NULL);
    CHECK(zmd_last_error_code() == ZMD_ERR_INVALID_ARGUMENT);
    CHECK(strcmp(zmd_error_name(ZMD_ERR_INVALID_ARGUMENT), "INVALID_ARGUMENT") == 0);
    CHECK(strstr(zmd_last_error_message(), "INVALID_ARGUMENT") != NULL);

    zmd_error_info_t info;
    CHECK(zmd_last_error_info(&info) == true);
    CHECK(info.code == ZMD_ERR_INVALID_ARGUMENT);
    CHECK(strcmp(info.name, "INVALID_ARGUMENT") == 0);
    CHECK(zmd_last_error_info(NULL) == false);

    zmd_str_t bad_html = zmd_to_html(NULL, 10, false);
    CHECK(bad_html.ptr == NULL && bad_html.len == 0);
    CHECK(zmd_last_error_code() == ZMD_ERR_INVALID_ARGUMENT);
    zmd_string_free(bad_html);

    zmd_str_t bad_doc_html = zmd_doc_to_html(NULL, false);
    CHECK(bad_doc_html.ptr == NULL && bad_doc_html.len == 0);
    CHECK(zmd_last_error_code() == ZMD_ERR_INVALID_ARGUMENT);
    zmd_string_free(bad_doc_html);

    /* Deep blockquote nesting (> max_nesting_depth = 256) on line 2 triggers DEPTH_LIMIT_EXCEEDED */
    const char *prefix = "ok\n";
    size_t depth = 280;
    size_t deep_len = strlen(prefix) + depth * 2 + 1;
    char *deep = (char *)malloc(deep_len);
    CHECK(deep != NULL);
    memcpy(deep, prefix, strlen(prefix));
    for (size_t i = 0; i < depth; ++i) {
        deep[strlen(prefix) + i * 2] = '>';
        deep[strlen(prefix) + i * 2 + 1] = ' ';
    }
    deep[deep_len - 1] = 'x';
    zmd_str_t deep_html = zmd_to_html(deep, deep_len, false);
    free(deep);
    CHECK(deep_html.ptr == NULL && deep_html.len == 0);
    CHECK(zmd_last_error_code() == ZMD_ERR_DEPTH_LIMIT_EXCEEDED);
    CHECK(zmd_last_error_info(&info) == true);
    CHECK(strcmp(info.name, "DEPTH_LIMIT_EXCEEDED") == 0);
    CHECK(info.line == 2);
    CHECK(info.offset >= strlen(prefix));

    /* Valid empty input clears thread-local error state */
    zmd_str_t empty_html = zmd_to_html("", 0, false);
    CHECK(empty_html.ptr != NULL && empty_html.len == 0);
    CHECK(zmd_last_error_code() == ZMD_ERR_OK);
    CHECK(zmd_last_error_info(&info) == false);
    CHECK(strcmp(zmd_last_error_message(), "") == 0);
    zmd_string_free(empty_html);

    zmd_str_t empty_null_html = zmd_to_html(NULL, 0, false);
    CHECK(empty_null_html.ptr != NULL && empty_null_html.len == 0);
    zmd_string_free(empty_null_html);

    ZMdDocument *empty_doc = zmd_parse("", 0);
    CHECK(empty_doc != NULL);
    zmd_str_t empty_doc_html = zmd_doc_to_html(empty_doc, false);
    CHECK(empty_doc_html.ptr != NULL && empty_doc_html.len == 0);
    zmd_string_free(empty_doc_html);
    zmd_free(empty_doc);

    zmd_str_t bogus_str = { NULL, 10 };
    zmd_string_free(bogus_str);

    printf("z-md C-ABI assertions OK!\n");
    return 0;
}
