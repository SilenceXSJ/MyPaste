#pragma once
#include <stdint.h>
#include <stddef.h>

// Swift owns inputs and serializes calls per handle. Borrowed output is valid
// only until mp_free_reply. No image bytes are passed through JSON.
typedef struct MPDatabase MPDatabase;
typedef struct MPReply MPReply;
typedef struct { const void *data; size_t len; } MPBytes;

MPDatabase *mp_open(const char *root, MPReply **error);
MPReply *mp_call(MPDatabase *database, const char *json, const MPBytes *buffers, size_t count);
const char *mp_json(const MPReply *result);
MPBytes mp_buffer(const MPReply *result, size_t index);
void mp_free_reply(MPReply *result);
void mp_close(MPDatabase *database);
