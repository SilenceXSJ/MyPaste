#pragma once
#include <stdint.h>
#include <stddef.h>
#include <stdbool.h>

// Swift owns inputs and serializes calls per handle. Borrowed output is valid
// only until mp_free_reply. No image bytes are passed through JSON.
typedef struct MPDatabase MPDatabase;
typedef struct MPReply MPReply;
typedef struct { const void *data; size_t len; } MPBytes;

// Synchronous drag preflight, only metadata, no access to the database.
bool mp_drop_allowed(const char *json);
MPDatabase *mp_open(const char *root, MPReply **error);
MPReply *mp_call(MPDatabase *database, const char *json, const MPBytes *buffers, size_t count);
const char *mp_json(const MPReply *result);
// For list replies buffer 0 contains count consecutive native int64_t IDs.
MPBytes mp_buffer(const MPReply *result, size_t index);
void mp_free_reply(MPReply *result);
void mp_close(MPDatabase *database);
