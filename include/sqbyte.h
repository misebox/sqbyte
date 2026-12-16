#ifndef SQBYTE_H
#define SQBYTE_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct sqbyte_db sqbyte_db;
typedef struct sqbyte_stmt sqbyte_stmt;

/* Functions returning int return SQBYTE_OK or a negative error code. */
enum {
    SQBYTE_OK = 0,
    SQBYTE_ROW = 1, /* only from sqbyte_step */
    SQBYTE_ERROR_SQL = -1,
    SQBYTE_ERROR_CONSTRAINT = -2,
    SQBYTE_ERROR_BUSY = -3,
    SQBYTE_ERROR_READ_ONLY = -4,
    SQBYTE_ERROR_CANT_OPEN = -5,
    SQBYTE_ERROR_IO = -6,
    SQBYTE_ERROR_CORRUPT = -7,
    SQBYTE_ERROR_NOT_A_DATABASE = -8,
    SQBYTE_ERROR_UNSUPPORTED = -9,
    SQBYTE_ERROR_NO_MEMORY = -10,
    SQBYTE_ERROR_INTERRUPTED = -11,
    SQBYTE_ERROR_SCHEMA_CHANGED = -12
};

enum {
    SQBYTE_NULL = 0,
    SQBYTE_INTEGER = 1,
    SQBYTE_REAL = 2,
    SQBYTE_TEXT = 3,
    SQBYTE_BLOB = 4
};

/* The library version, such as "0.1.0". */
const char *sqbyte_version(void);

/* An empty path or ":memory:" opens an in-memory database. */
int sqbyte_open(const char *path, sqbyte_db **db);

/* Finalize every statement first. */
void sqbyte_close(sqbyte_db *db);

/* Describes the last failure. Valid until the next call on db. */
const char *sqbyte_error(sqbyte_db *db);

/* Runs every statement in sql and discards result rows. */
int sqbyte_exec(sqbyte_db *db, const char *sql);

int64_t sqbyte_changes(const sqbyte_db *db);
int64_t sqbyte_last_insert_rowid(const sqbyte_db *db);

/* Compiles the first statement in sql. consumed (may be NULL) receives its length in bytes. */
int sqbyte_prepare(sqbyte_db *db, const char *sql, sqbyte_stmt **stmt, size_t *consumed);
void sqbyte_finalize(sqbyte_stmt *stmt);

/* Returns SQBYTE_ROW for each row, then SQBYTE_OK. The next call starts over. */
int sqbyte_step(sqbyte_stmt *stmt);

/* Stops execution and keeps the bound values. */
void sqbyte_reset(sqbyte_stmt *stmt);

/* Parameter indexes start at 1. Text and blobs are copied. */
int sqbyte_parameter_count(const sqbyte_stmt *stmt);
int sqbyte_parameter_index(const sqbyte_stmt *stmt, const char *name); /* 0 if not found */
int sqbyte_bind_null(sqbyte_stmt *stmt, int index);
int sqbyte_bind_int(sqbyte_stmt *stmt, int index, int64_t value);
int sqbyte_bind_real(sqbyte_stmt *stmt, int index, double value);
int sqbyte_bind_text(sqbyte_stmt *stmt, int index, const char *text, size_t length);
int sqbyte_bind_blob(sqbyte_stmt *stmt, int index, const void *bytes, size_t length);

/*
 * Column indexes start at 0. Returned pointers are not NUL-terminated and stay
 * valid until the next sqbyte_step, sqbyte_reset or sqbyte_finalize.
 */
int sqbyte_column_count(const sqbyte_stmt *stmt);
const char *sqbyte_column_name(const sqbyte_stmt *stmt, int index, size_t *length);
int sqbyte_column_type(const sqbyte_stmt *stmt, int index);
int64_t sqbyte_column_int(const sqbyte_stmt *stmt, int index);
double sqbyte_column_real(const sqbyte_stmt *stmt, int index);
/* NULL unless the value is SQBYTE_TEXT or SQBYTE_BLOB. */
const char *sqbyte_column_bytes(const sqbyte_stmt *stmt, int index, size_t *length);

/* Returns the database file content, or NULL on failure. Release it with sqbyte_free. */
unsigned char *sqbyte_serialize(sqbyte_db *db, size_t *length);

/* Replaces the content of an in-memory database. */
int sqbyte_deserialize(sqbyte_db *db, const unsigned char *bytes, size_t length);

void *sqbyte_alloc(size_t length);
void sqbyte_free(void *bytes, size_t length);

#ifdef __cplusplus
}
#endif

#endif
