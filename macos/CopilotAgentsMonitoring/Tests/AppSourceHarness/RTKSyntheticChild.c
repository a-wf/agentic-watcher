// Test-owned libc-only executable. No RTK, Foundation startup, file reads,
// shell, or subprocesses. Reports the actual exec environment and null stdin.
#include <limits.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

extern char **environ;

static void json_string(const char *text, size_t count) {
    putchar('"');
    for (size_t i = 0; i < count; ++i) {
        unsigned char c = (unsigned char)text[i];
        if (c == '"' || c == '\\') { putchar('\\'); putchar(c); }
        else if (c < 0x20) { printf("\\u%04x", c); }
        else { putchar(c); }
    }
    putchar('"');
}

int main(int argc, char **argv) {
    printf("{\"arguments\":[");
    for (int i = 1; i < argc; ++i) {
        if (i > 1) { putchar(','); }
        json_string(argv[i], strlen(argv[i]));
    }
    printf("],\"environment\":{");
    int first = 1;
    for (char **entry = environ; *entry; ++entry) {
        const char *separator = strchr(*entry, '=');
        if (!separator) { continue; }
        if (!first) { putchar(','); }
        first = 0;
        json_string(*entry, (size_t)(separator - *entry));
        putchar(':');
        json_string(separator + 1, strlen(separator + 1));
    }
    printf("},\"cwd\":");
    char cwd[PATH_MAX];
    if (!getcwd(cwd, sizeof(cwd))) { return 2; }
    json_string(cwd, strlen(cwd));
    char byte;
    printf(",\"stdinEOF\":%s}", read(STDIN_FILENO, &byte, 1) == 0 ? "true" : "false");
    return 0;
}
