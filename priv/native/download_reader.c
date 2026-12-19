#define _GNU_SOURCE
#define _DARWIN_C_SOURCE
#define _POSIX_C_SOURCE 200809L
#include <errno.h>
#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

static int number(const char *text, uint64_t *value) {
  char *end;
  errno = 0;
  *value = strtoull(text, &end, 10);
  return !errno && *text && !*end && *text != '-';
}

static int open_file(const char *path) {
  if (*path != '/') return -1;
  char *copy = strdup(path);
  if (!copy) return -1;
  int directory = open("/", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
  char *save;
  char *part = strtok_r(copy, "/", &save);
  int file = -1;
  while (directory >= 0 && part) {
    char *next = strtok_r(NULL, "/", &save);
    if (!strcmp(part, ".") || !strcmp(part, "..")) break;
    int flags = O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK;
    if (next) flags |= O_DIRECTORY;
    int opened = openat(directory, part, flags);
    if (!next) { file = opened; break; }
    close(directory);
    directory = opened;
    part = next;
  }
  if (directory >= 0) close(directory);
  free(copy);
  return file;
}

int main(int argc, char **argv) {
  uint64_t device, inode, limit;
  if (argc != 5 || !number(argv[2], &device) || !number(argv[3], &inode) ||
      !number(argv[4], &limit) || limit > 300000000) return 1;
  int file = open_file(argv[1]);
  struct stat info;
  if (file < 0) return 1;
  if (fstat(file, &info) || !S_ISREG(info.st_mode) || info.st_nlink != 1 ||
      (uint64_t)info.st_dev != device || (uint64_t)info.st_ino != inode ||
      info.st_size < 0 || (uint64_t)info.st_size > limit) {
    close(file);
    return 1;
  }
  unsigned char buffer[65536];
  uint64_t remaining = limit + 1;
  int status = 0;
  while (remaining) {
    size_t amount = remaining < sizeof(buffer) ? (size_t)remaining : sizeof(buffer);
    ssize_t count = read(file, buffer, amount);
    if (count < 0 && errno == EINTR) continue;
    if (count < 0) { status = 1; break; }
    if (!count) break;
    remaining -= (uint64_t)count;
    for (ssize_t sent = 0; sent < count;) {
      ssize_t written = write(STDOUT_FILENO, buffer + sent, (size_t)(count - sent));
      if (written < 0 && errno == EINTR) continue;
      if (written <= 0) { close(file); return 1; }
      sent += written;
    }
  }
  close(file);
  return status;
}
