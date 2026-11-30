#include "OvertoneTagLib.h"
#include "fileref.h"
#include "tfilestream.h"
#include "tpropertymap.h"
#include <memory>

struct OvertoneTags {
    OvertoneTags(const char *path, bool read_duration)
        : stream(path, true), file(&stream, read_duration, TagLib::AudioProperties::Fast) {}

    TagLib::FileStream stream;
    TagLib::FileRef file;
};

OvertoneTags *overtone_tags_open(const char *path, bool read_duration)
{
    auto tags = std::make_unique<OvertoneTags>(path, read_duration);
    return tags->file.isNull() ? nullptr : tags.release();
}

void overtone_tags_close(OvertoneTags *file)
{
    delete file;
}

double overtone_tags_duration(const OvertoneTags *file)
{
    auto properties = file->file.audioProperties();
    return properties ? properties->lengthInMilliseconds() / 1000.0 : 0.0;
}

void overtone_tags_text(const OvertoneTags *file, OvertoneTagReceiver receive, void *context)
{
    auto properties = file->file.properties();
    for(const char *key : {"TITLE", "ARTIST", "ALBUM", "LYRICS", "REPLAYGAIN_TRACK_GAIN", "REPLAYGAIN_TRACK_PEAK",
                          "REPLAYGAIN_ALBUM_GAIN", "REPLAYGAIN_ALBUM_PEAK"}) {
        auto found = properties.find(key);
        if(found == properties.end())
            continue;

        for(const auto &value : found->second)
            receive(context, key, value.toCString(true));
    }
}

void overtone_tags_artwork(const OvertoneTags *file, size_t limit, OvertoneImageReceiver receive, void *context)
{
    for(const auto &picture : file->file.complexProperties("PICTURE")) {
        auto entry = picture.find("data");
        if(entry == picture.end())
            continue;

        auto data = entry->second.toByteVector();
        if(!data.isEmpty() && data.size() <= limit) {
            receive(context, data.data(), data.size());
            return;
        }
    }
}
