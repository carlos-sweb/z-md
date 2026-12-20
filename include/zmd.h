#ifndef ZMD_H
#define ZMD_H

#include <stddef.h>
#include <stdint.h>
#include <stdbool.h>

#ifdef __cplusplus
extern "C" {
#endif

#define ZMD_ABI_VERSION  1u
#define ZMD_NODE_INVALID 0xFFFFFFFFu

typedef struct ZMdDocument ZMdDocument;
typedef struct ZMdNode ZMdNode;

typedef struct {
    const char *ptr;
    size_t len;
} zmd_str_t;

typedef enum {
    ZMD_NODE_DOCUMENT       = 0,
    ZMD_NODE_BLOCK_QUOTE    = 1,
    ZMD_NODE_LIST           = 2,
    ZMD_NODE_ITEM           = 3,
    ZMD_NODE_THEMATIC_BREAK = 4,
    ZMD_NODE_HEADING        = 5,
    ZMD_NODE_CODE_BLOCK     = 6,
    ZMD_NODE_HTML_BLOCK     = 7,
    ZMD_NODE_PARAGRAPH      = 8,
    ZMD_NODE_TEXT           = 9,
    ZMD_NODE_SOFTBREAK      = 10,
    ZMD_NODE_LINEBREAK      = 11,
    ZMD_NODE_CODE           = 12,
    ZMD_NODE_HTML_INLINE    = 13,
    ZMD_NODE_EMPH           = 14,
    ZMD_NODE_STRONG         = 15,
    ZMD_NODE_LINK           = 16,
    ZMD_NODE_IMAGE          = 17
} zmd_node_kind_t;

uint32_t zmd_abi_version(void);
const char *zmd_version(void);

/* One-shot Markdown -> HTML5 conversion. Free result with zmd_string_free.
 * Returns {NULL, 0} on error or invalid FFI input (input == NULL && input_len > 0);
 * returns {ptr != NULL, 0} for valid empty HTML output. */
zmd_str_t zmd_to_html(const char *input, size_t input_len, bool safe_mode);
void zmd_string_free(zmd_str_t s);

/* Parse into AST Document for inspection or rendering */
ZMdDocument *zmd_parse(const char *input, size_t input_len);
void zmd_free(ZMdDocument *doc);
/* Render parsed Document to HTML5. Returns {NULL, 0} on doc == NULL or error;
 * returns {ptr != NULL, 0} for valid empty HTML output. */
zmd_str_t zmd_doc_to_html(const ZMdDocument *doc, bool safe_mode);
const ZMdNode *zmd_doc_root(const ZMdDocument *doc);

/* AST node inspection. zmd_node_kind(NULL) returns ZMD_NODE_INVALID (0xFFFFFFFFu). */
uint32_t zmd_node_kind(const ZMdNode *node);
const ZMdNode *zmd_node_first_child(const ZMdNode *node);
const ZMdNode *zmd_node_next(const ZMdNode *node);
zmd_str_t zmd_node_literal(const ZMdNode *node);
zmd_str_t zmd_node_url(const ZMdNode *node);
zmd_str_t zmd_node_title(const ZMdNode *node);
zmd_str_t zmd_node_info(const ZMdNode *node);
uint8_t zmd_node_heading_level(const ZMdNode *node);
bool zmd_node_list_ordered(const ZMdNode *node);
bool zmd_node_list_tight(const ZMdNode *node);
uint32_t zmd_node_list_start(const ZMdNode *node);

#ifdef __cplusplus
}
#endif

#endif /* ZMD_H */
