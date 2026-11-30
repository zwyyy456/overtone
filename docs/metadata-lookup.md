# Online cover lookup

Set `OVERTONE_METADATA_CONTACT` in the Overtone target to a public support URL or a role email address monitored by the app maintainer. This value is included in MusicBrainz requests as part of the User-Agent header. Builds without a contact continue to display embedded and source-provided covers.

On a Local or WebDAV track with a title, artist, album, and no cover, open Now Playing and choose **Find Cover Online**. Overtone asks MusicBrainz for a matching recording, then fetches the front cover from Cover Art Archive if the results identify one release group.
