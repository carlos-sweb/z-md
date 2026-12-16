#include "zmd.h"
#include <assert.h>
#include <stdio.h>
#include <string.h>

int main(void) {
    assert(zmd_abi_version() == 1);
    printf("z-md C-ABI v%u (%s)\n", zmd_abi_version(), zmd_version());

    const char *md = "# Title\n\nHello **world**!\n";
    zmd_str_t html = zmd_to_html(md, strlen(md), false);
    const char *expected = "<h1>Title</h1>\n<p>Hello <strong>world</strong>!</p>\n";
    assert(html.len == strlen(expected));
    assert(memcmp(html.ptr, expected, html.len) == 0);
    zmd_string_free(html);

    ZMdDocument *doc = zmd_parse(md, strlen(md));
    assert(doc != NULL);
    const ZMdNode *root = zmd_doc_root(doc);
    assert(zmd_node_kind(root) == ZMD_NODE_DOCUMENT);
    const ZMdNode *h1 = zmd_node_first_child(root);
    assert(h1 != NULL && zmd_node_kind(h1) == ZMD_NODE_HEADING);
    assert(zmd_node_heading_level(h1) == 1);
    zmd_free(doc);

    /* FFI boundary hardening */
    assert(zmd_parse(NULL, 10) == NULL);
    zmd_str_t bad_html = zmd_to_html(NULL, 10, false);
    assert(bad_html.len == 0);
    zmd_str_t null_str = { NULL, 10 };
    zmd_string_free(null_str);

    printf("z-md C-ABI assertions OK!\n");
    return 0;
}
