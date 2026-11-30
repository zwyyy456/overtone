#ifndef OVERTONE_TAGLIB_H
#define OVERTONE_TAGLIB_H

#include <stdbool.h>
#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct OvertoneTags OvertoneTags;
typedef void (*OvertoneTagReceiver)(void *context, const char *key, const char *value);
typedef void (*OvertoneImageReceiver)(void *context, const char *bytes, size_t count);

OvertoneTags *overtone_tags_open(const char *path, bool read_duration);
void overtone_tags_close(OvertoneTags *file);
double overtone_tags_duration(const OvertoneTags *file);
void overtone_tags_text(const OvertoneTags *file, OvertoneTagReceiver receive, void *context);
void overtone_tags_artwork(const OvertoneTags *file, size_t limit, OvertoneImageReceiver receive, void *context);

#ifdef __cplusplus
}
#endif

#endif
