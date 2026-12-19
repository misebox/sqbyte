/* SQL ファイルを SQLite で実行し、replay と同じ書式で結果を書き出す
 * 使い方: record FILE.sql > FILE.expected */
#include <sqlite3.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static char *read_file(const char *path) {
  FILE *file = fopen(path, "rb");
  if (!file) exit(2);
  fseek(file, 0, SEEK_END);
  long size = ftell(file);
  rewind(file);
  char *text = malloc(size + 1);
  text[fread(text, 1, size, file)] = 0;
  fclose(file);
  return text;
}

static void print_escaped(const char *text, int size) {
  for (int i = 0; i < size; i++) {
    if (text[i] == '\n') fputs("\\n", stdout);
    else putchar(text[i]);
  }
}

static void print_column(sqlite3_stmt *statement, int i) {
  const unsigned char *bytes;
  switch (sqlite3_column_type(statement, i)) {
    case SQLITE_NULL:
      fputs("NULL", stdout);
      break;
    case SQLITE_BLOB:
      bytes = sqlite3_column_blob(statement, i);
      fputs("x'", stdout);
      for (int k = 0; k < sqlite3_column_bytes(statement, i); k++) printf("%02x", bytes[k]);
      putchar('\'');
      break;
    default:
      print_escaped((const char *)sqlite3_column_text(statement, i), sqlite3_column_bytes(statement, i));
  }
}

static void print_error(sqlite3 *db) {
  const char *message = sqlite3_errmsg(db);
  fputs("Error: ", stdout);
  print_escaped(message, (int)strlen(message));
  putchar('\n');
}

static void run_block(sqlite3 *db, const char *sql) {
  while (*sql) {
    sqlite3_stmt *statement = 0;
    if (sqlite3_prepare_v2(db, sql, -1, &statement, &sql) != SQLITE_OK) return print_error(db);
    if (!statement) continue;
    int code;
    while ((code = sqlite3_step(statement)) == SQLITE_ROW) {
      for (int i = 0; i < sqlite3_column_count(statement); i++) {
        if (i) putchar('|');
        print_column(statement, i);
      }
      putchar('\n');
    }
    if (code != SQLITE_DONE) print_error(db);
    sqlite3_finalize(statement);
    if (code != SQLITE_DONE) return;
  }
}

int main(int argc, char **argv) {
  if (argc != 2) return 2;
  char *rest = read_file(argv[1]);
  sqlite3 *db = 0;
  sqlite3_open(":memory:", &db);
  for (int number = 1; rest; number++) {
    char *block = rest;
    char *end = strncmp(rest, "--==", 4) == 0 ? rest : strstr(rest, "\n--==");
    int resets = 0;
    rest = 0;
    if (end) {
      if (*end == '\n') *end++ = 0;
      resets = strncmp(end, "--==reset", 9) == 0;
      if (end == block) block = "";
      rest = strchr(end, '\n');
      *end = 0;
      if (rest) rest++;
    }
    if (*block) {
      printf("# %d\n", number);
      run_block(db, block);
    }
    if (resets) {
      sqlite3_close_v2(db);
      sqlite3_open(":memory:", &db);
    }
  }
  sqlite3_close_v2(db);
  return 0;
}
