# normalizetrackinfo
Process MKV files to rename track name comments in a standard way. No more will you get a file where something like the video track comment is "HEVC Encoded by Hot Fluffy Bunny L33T Group!" Every track is standardized with codec and subtitle name comments that make sense. For example a file might have each of these for its tracks:

```
Codec    Track Comment
HEVC     HEVC Dolby Vision
E-AC-3   English Dolby Digital Plus 5.1
HDMV PGS English
HDMV PGS Japanese
HDMV PGS English Commentary - Director Harold Ramis
HDMV PGS English Commentary - Cast
```

This can clean up a media center that displays this information and make it much easier to read.

*Process*
- When processing files, the changes are processed directly to the file with mkvproedit, no remuxing is necessary.
- Tracks get language names comments if available such as "English" as well as special tracks like Commentary, Director, etc. are standardized.
- For Subtitle/Audio tracks labelled as und (undefined) the script will also look at the existing Track Name comment to attempt to find a language there.  For example, if a comment contains "English Commentary" and the track is und, it will be changed to eng. If a track is still und, it'll get a Track name comment of "English (und)" since it is presumed to be English.

This script is useful to call with a tool like Tdarr for use in a flow. Your Tdarr OS will still require the below dependencies installed. If Tdarr ever includes all of the below items available to flows, I'd probably do a proper plug-in for it.

*Requirements*

1. ffprobe
2. mkvpropedit
3. jq

*AI Disclosure*

Much of the script is written by me, however, some of the more complex items such as language formatting, detection, and parsing I needed some help with how to accomplish. AI was used to help write some of these functions with me doing code review and testing. AI did not have direct access to modify this script, I used browser chat with needed copy/pasted sections for assistance. AI also assisted with the version change summaries.
