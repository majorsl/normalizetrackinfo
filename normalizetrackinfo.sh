#!/usr/bin/env bash
# Version 1.5.3-single
#
# Single-file MKV metadata normalization, intended to be called from
# Tdarr (or anything else that passes one file at a time).
#
# Uses ffprobe for analysis and mkvpropedit for metadata-only edits.
# Media streams are NOT re-encoded or remuxed.
#
# Exit codes:
#   0  success (updated, updated with warnings, or nothing to change)
#   1  ffprobe or mkvpropedit failed
#   2  bad arguments / file not found
#   3  required program missing
#
# 1.5.3-single:
#   - Undefined-language (und) audio/subtitle tracks are no longer retagged
#     to English. The language tag stays "und" and the title is built with
#     the label in UND_LABEL (default "English (und)"), so you can tell a
#     track was never tagged English. Set UND_LABEL near the top to change
#     it. Tracks whose title names another language are still left alone
#     (see 1.5.2).
#
# 1.5.2-single:
#   - Audio and subtitle tracks with an undefined language (und) are no
#     longer relabeled English when their title names another language
#     (e.g. "Hong Kong Traditional"). Those tracks are left completely
#     alone: language tag and title are not changed.
#
# 1.5.1-single:
#   - Subtitle naming now mirrors convertsub 1.2.4. Commentary titles keep
#     their role and name text instead of collapsing to a bare label:
#       "Commentary by Director Harold Remis"
#           -> "English Director Commentary - Harold Remis"
#   - Commentary detection is broader (director, cast, producer, writer,
#     filmmaker, composer, cinematographer, editor, commentator) and
#     supports several roles at once ("Director & Cast Commentary").
#     "Director's Cut" and similar are not treated as commentary.
#   - is_sdh() uses the same whole-word rules as convertsub
#     (SDH, CC, HI, hearing, deaf, caption(s)).
#   - Audio: any commentary title that carries a name is preserved as-is
#     (previously only "Commentary by/with/featuring ..." was).
#     Unnamed commentary still gets "<Lang> <Role> Commentary <Codec> <Ch>".
#   - Role/name helpers are pure bash (no sed), so they do not depend on
#     GNU sed.
#
# 1.5.0-single (same fixes as the batch script 1.5.0):
#   - mkvpropedit runs with SIGINT/SIGTERM ignored so it cannot be killed
#     mid-write by a terminal Ctrl+C or a polite worker cancel. (A hard
#     SIGKILL can still stop it; nothing can prevent that.)
#   - SDH/CC/HI detection matches whole words only ("Chinese" and
#     "Hindi" are no longer tagged SDH).
#   - Commentary role detection matches whole words only and ignores
#     "Director's Cut" ("Podcast"/"Broadcast" no longer match "cast").
#   - Audio titles are trimmed before comparison, so tracks with an
#     unknown channel layout are no longer re-edited on every run.
#   - Optional DTS-HD MA / HRA / DTS:X and TrueHD Atmos naming
#     (AUDIO_PROFILE_DETAIL=1; set 0 for the old "DTS"/"Dolby TrueHD").
#   - Newlines in existing track titles are flattened.
#   - Per-stream jq calls replaced with pre-computed arrays.
#   - More language names; subtitle "und -> eng" is now logged.
#   - ffprobe/mkvpropedit no longer inherit stdin.
#   - FFMPEG and MKVPROPEDIT can be overridden from the environment.
#
# 1.4.2-single:
#   - Ignore ffprobe video streams marked as attached_pic.
#   - Subtitle naming mirrors convertsub 1.2.2.
#
# Note: keep is_sdh(), is_commentary(), commentary_role_label() and
# commentary_names() in sync with convertsub and the batch script if you
# want all of them to behave identically.

FFMPEG="${FFMPEG:-/usr/bin}"
MKVPROPEDIT="${MKVPROPEDIT:-/usr/bin/mkvpropedit}"
# Name used for tracks whose language tag is undefined (und) and whose
# title does not name another language. The tag itself is left as "und".
UND_LABEL="English (und)"

# 1 = distinguish DTS / DTS-HD MA / DTS-HD HRA / DTS:X and TrueHD Atmos
# 0 = old behavior ("DTS", "Dolby TrueHD")
# Changing this re-titles existing tracks the next time they are processed.
AUDIO_PROFILE_DETAIL=1

# --- Argument handling ---
if [[ -z "$1" ]]; then
    echo "Usage: $0 <file.mkv>"
    exit 2
fi

FILE="$1"

if [[ ! -f "$FILE" ]]; then
    echo "❌ File not found: $FILE"
    exit 2
fi

# --- Required programs ---
if [[ ! -x "$FFMPEG/ffprobe" ]]; then
    echo "❌ $FFMPEG/ffprobe not found."
    exit 3
fi

if [[ ! -x "$MKVPROPEDIT" ]]; then
    echo "❌ $MKVPROPEDIT not found."
    exit 3
fi

if ! command -v jq >/dev/null 2>&1; then
    echo "❌ jq not found."
    exit 3
fi

# --- Helper functions ---
codec_name() {
    case "$1" in
        eac3)      echo "Dolby Digital Plus" ;;
        ac3)       echo "Dolby Digital" ;;
        truehd)    echo "Dolby TrueHD" ;;
        dts)       echo "DTS" ;;
        aac)       echo "AAC" ;;
        opus)      echo "Opus" ;;
        flac)      echo "FLAC" ;;
        pcm*)      echo "PCM" ;;
        vorbis)    echo "Vorbis" ;;
        *)         echo "${1^^}" ;;
    esac
}

# Audio codec display name, using the ffprobe profile where it adds
# information (Atmos, DTS-HD variants).
audio_codec_display() {
    local codec="$1"
    local profile="$2"

    # E-AC-3 Atmos (always on, as in earlier versions).
    case "$codec|$profile" in
        "eac3|"*"Atmos"*) echo "Dolby Digital Plus Atmos"; return ;;
    esac

    if [[ "$AUDIO_PROFILE_DETAIL" -eq 1 ]]; then
        case "$codec|$profile" in
            "truehd|"*"Atmos"*)   echo "Dolby TrueHD Atmos"; return ;;
            "dts|"*"DTS:X"*)      echo "DTS:X"; return ;;
            "dts|"*"DTS-HD MA"*)  echo "DTS-HD MA"; return ;;
            "dts|"*"DTS-HD HRA"*) echo "DTS-HD HRA"; return ;;
        esac
    fi

    codec_name "$codec"
}

channel_name() {
    case "$1" in
        1)       echo "Mono" ;;
        2)       echo "Stereo" ;;
        6)       echo "5.1" ;;
        8)       echo "7.1" ;;
        0|"")    echo "" ;;
        *)       echo "${1}ch" ;;
    esac
}

language_name() {
    local lang="$1"

    # Use the base language from BCP 47-style tags such as en-US
    # or khk-Cyrl.
    lang="${lang%%[-_]*}"

    case "${lang,,}" in
        en|eng)            echo "English" ;;
        ja|jpn)            echo "Japanese" ;;
        fr|fra|fre)        echo "French" ;;
        de|ger|deu)        echo "German" ;;
        es|spa)            echo "Spanish" ;;
        it|ita)            echo "Italian" ;;
        pt|por)            echo "Portuguese" ;;
        ru|rus)            echo "Russian" ;;
        zh|zho|chi|cn|cmn) echo "Chinese" ;;
        yue)               echo "Cantonese" ;;
        ko|kor)            echo "Korean" ;;
        ar|ara)            echo "Arabic" ;;
        nl|dut|nld)        echo "Dutch" ;;
        sv|swe)            echo "Swedish" ;;
        no|nor|nb|nob|nn|nno) echo "Norwegian" ;;
        da|dan)            echo "Danish" ;;
        fi|fin)            echo "Finnish" ;;
        pl|pol)            echo "Polish" ;;
        cs|ces|cze)        echo "Czech" ;;
        sk|slk|slo)        echo "Slovak" ;;
        sl|slv)            echo "Slovenian" ;;
        hr|hrv)            echo "Croatian" ;;
        sr|srp)            echo "Serbian" ;;
        bg|bul)            echo "Bulgarian" ;;
        ro|ron|rum)        echo "Romanian" ;;
        hu|hun)            echo "Hungarian" ;;
        uk|ukr)            echo "Ukrainian" ;;
        tr|tur)            echo "Turkish" ;;
        el|gre|ell)        echo "Greek" ;;
        he|heb)            echo "Hebrew" ;;
        hi|hin)            echo "Hindi" ;;
        ta|tam)            echo "Tamil" ;;
        te|tel)            echo "Telugu" ;;
        th|tha)            echo "Thai" ;;
        vi|vie)            echo "Vietnamese" ;;
        id|ind)            echo "Indonesian" ;;
        ms|msa|may)        echo "Malay" ;;
        fil|tl|tgl)        echo "Filipino" ;;
        fa|fas|per)        echo "Persian" ;;
        ca|cat)            echo "Catalan" ;;
        *)                 echo "$1" ;;
    esac
}

video_codec_name() {
    case "$1" in
        av1)         echo "AV1" ;;
        hevc)        echo "HEVC" ;;
        h264)        echo "H.264" ;;
        h265)        echo "H.265" ;;
        vp9)         echo "VP9" ;;
        vp8)         echo "VP8" ;;
        vc1)         echo "VC-1" ;;
        mpeg2video)  echo "MPEG-2" ;;
        mpeg4)       echo "MPEG-4" ;;
        msvideo1)    echo "MS Video 1" ;;
        theora)      echo "Theora" ;;
        *)           echo "${1^^}" ;;
    esac
}

# Safely trim leading and trailing whitespace.
# Unlike xargs, this does not interpret quotes, apostrophes,
# backslashes, or other characters in metadata.
trim_whitespace() {
    local value="$1"

    # Remove leading whitespace
    value="${value#"${value%%[![:space:]]*}"}"

    # Remove trailing whitespace
    value="${value%"${value##*[![:space:]]}"}"

    printf '%s' "$value"
}

# Lowercase, replace every non-alphanumeric character with a space, and
# pad with spaces so whole-word matching is a simple substring test.
# "Director's Commentary" -> " director s commentary "
norm_words() {
    local s="${1,,}"
    s="${s//[^[:alnum:]]/ }"
    printf ' %s ' "$s"
}

# has_word "<title>" "<word>"  -> success if <word> is a whole word.
has_word() {
    local n
    n="$(norm_words "$1")"
    [[ "$n" == *" $2 "* ]]
}

# Guess a language from words in a track title, for tracks whose language
# tag is undefined. Prints a language name, or nothing if none is found.
# "English" wins if it appears anywhere. Whole words only.
#   "Hong Kong Traditional" -> Chinese
#   "Latin American"        -> Spanish
infer_lang_from_title() {
    local n pair
    n="$(norm_words "$1")"

    if [[ "$n" == *" english "* ]]; then
        echo "English"
        return 0
    fi

    local map=(
        "chinese:Chinese" "mandarin:Chinese" "cantonese:Chinese"
        "traditional:Chinese" "simplified:Chinese" "hong kong:Chinese"
        "taiwan:Chinese" "taiwanese:Chinese"
        "japanese:Japanese" "korean:Korean" "french:French"
        "german:German" "spanish:Spanish" "castilian:Spanish"
        "latin american:Spanish" "portuguese:Portuguese"
        "brazilian:Portuguese" "italian:Italian" "russian:Russian"
        "arabic:Arabic" "dutch:Dutch" "flemish:Dutch" "swedish:Swedish"
        "norwegian:Norwegian" "danish:Danish" "finnish:Finnish"
        "polish:Polish" "czech:Czech" "slovak:Slovak"
        "slovenian:Slovenian" "croatian:Croatian" "serbian:Serbian"
        "bulgarian:Bulgarian" "romanian:Romanian" "hungarian:Hungarian"
        "ukrainian:Ukrainian" "turkish:Turkish" "greek:Greek"
        "hebrew:Hebrew" "hindi:Hindi" "tamil:Tamil" "telugu:Telugu"
        "thai:Thai" "vietnamese:Vietnamese" "indonesian:Indonesian"
        "malay:Malay" "filipino:Filipino" "tagalog:Filipino"
        "persian:Persian" "farsi:Persian" "catalan:Catalan"
    )

    for pair in "${map[@]}"; do
        if [[ "$n" == *" ${pair%%:*} "* ]]; then
            echo "${pair#*:}"
            return 0
        fi
    done

    return 0
}

# Determine whether a subtitle is SDH/CC/HI (whole words only, so
# "Chinese", "Hindi", "Hitchcock" and "Phil" are not misdetected).
is_sdh() {
    local title="$1"
    local hearing="$2"
    local n

    [[ "$hearing" == "1" ]] && return 0

    n="$(norm_words "$title")"

    [[ "$n" == *" sdh "*     ||
       "$n" == *" cc "*      ||
       "$n" == *" hi "*      ||
       "$n" == *" hearing "* ||
       "$n" == *" deaf "*    ||
       "$n" == *" caption "* ||
       "$n" == *" captions "* ]]
}

# Is this title a commentary track?
# True if it contains commentary-related words as whole words.
# "Director's Cut" (a "cut" word with no "commentary" word) is not.
is_commentary() {
    local title="$1"
    local w
    local found=1

    for w in commentary commentaries commentator commentators comments \
             director directors cast producer producers writer writers \
             screenwriter screenwriters filmmaker filmmakers composer \
             composers cinematographer cinematographers editor editors; do
        if has_word "$title" "$w"; then
            found=0
            break
        fi
    done

    [[ "$found" -ne 0 ]] && return 1

    if has_word "$title" cut &&
       ! has_word "$title" commentary &&
       ! has_word "$title" commentaries; then
        return 1
    fi

    return 0
}

# Prints "[Role[ & Role]...] Commentary", e.g. "Director & Cast Commentary"
# or just "Commentary" when no role word is present.
commentary_role_label() {
    local title="$1"
    local roles=()
    local role_str=""

    if has_word "$title" director || has_word "$title" directors; then
        roles+=("Director")
    fi
    if has_word "$title" cast; then
        roles+=("Cast")
    fi
    if has_word "$title" producer || has_word "$title" producers; then
        roles+=("Producer")
    fi
    if has_word "$title" writer || has_word "$title" writers ||
       has_word "$title" screenwriter || has_word "$title" screenwriters; then
        roles+=("Writer")
    fi
    if has_word "$title" filmmaker || has_word "$title" filmmakers; then
        roles+=("Filmmaker")
    fi
    if has_word "$title" composer || has_word "$title" composers; then
        roles+=("Composer")
    fi
    if has_word "$title" cinematographer || has_word "$title" cinematographers; then
        roles+=("Cinematographer")
    fi
    if has_word "$title" editor || has_word "$title" editors; then
        roles+=("Editor")
    fi

    if [[ ${#roles[@]} -gt 0 ]]; then
        role_str=$(printf '%s & ' "${roles[@]}")
        role_str="${role_str% & } "
    fi

    printf '%sCommentary' "$role_str"
}

# Prints whatever is left of a commentary title after removing language,
# role, SDH and boilerplate words, i.e. the person's name(s).
#   "Commentary by Director Harold Remis"            -> "Harold Remis"
#   "Commentary with Harold Ramis and Judd Apatow"   -> "Harold Ramis and Judd Apatow"
#   "English Director Commentary"                    -> ""
#
# commentary_names "<title>" [audio]
#   audio=1 additionally ignores codec and channel words, so a title this
#   script generated earlier ("English Commentary Dolby Digital Stereo")
#   is not mistaken for a named commentary.
commentary_names() {
    local title="$1"
    local audio="${2:-0}"
    local t w lw core
    local words=()
    local out=()
    # Kept in a variable: a literal "}" inside the bracket expression
    # would otherwise terminate the ${...//.../...} expansion early.
    local seps='[][(){}:,;]'

    # Brackets and similar become spaces; hyphens inside names survive.
    t="${title//$seps/ }"
    read -ra words <<< "$t"

    for w in "${words[@]}"; do
        # Keep "&" as a connector between names.
        if [[ "$w" == "&" ]]; then
            out+=("&")
            continue
        fi

        lw="${w,,}"
        lw="${lw%\'s}"
        lw="${lw%’s}"
        core="${lw//[^[:alnum:]]/}"

        # Punctuation-only tokens such as "-" are dropped.
        [[ -z "$core" ]] && continue

        case "$core" in
            english|eng|japanese|chinese|korean|french|spanish|german|\
            italian|russian|portuguese|audio|cut|track|commentary|commentaries|\
            commentator|commentators|comments|by|with|featuring|feat|the|\
            forced|default|subtitle|subtitles|sub|subs|pgs|\
            director|directors|cast|producer|producers|writer|writers|\
            screenwriter|screenwriters|filmmaker|filmmakers|composer|\
            composers|cinematographer|cinematographers|editor|editors|\
            sdh|cc|hi|hearing|impaired|deaf|closed|caption|captions|und)
                continue ;;
        esac

        if [[ "$audio" == "1" ]]; then
            case "$core" in
                dolby|digital|plus|atmos|truehd|dts|hd|ma|hra|x|aac|opus|\
                flac|pcm|vorbis|ac3|eac3|stereo|mono|surround|lossless|\
                mp2|mp3|[0-9]*)
                    continue ;;
            esac
        fi

        out+=("$w")
    done

    # Drop dangling connectors at either end.
    while [[ ${#out[@]} -gt 0 &&
             ( "${out[0],,}" == "and" || "${out[0]}" == "&" ) ]]; do
        out=("${out[@]:1}")
    done
    while [[ ${#out[@]} -gt 0 ]]; do
        w="${out[${#out[@]}-1]}"
        if [[ "${w,,}" == "and" || "$w" == "&" ]]; then
            out=("${out[@]:0:${#out[@]}-1}")
        else
            break
        fi
    done

    printf '%s' "${out[*]}"
}

# jq over the ffprobe JSON.
jqs() {
    printf '%s\n' "$streams_json" | jq "$@"
}

# One value per real (non-cover-art) video stream for a given ffprobe field.
video_field() {
    jqs -r --arg f "$1" '
        .streams[] |
        select(
            .codec_type=="video" and
            (.disposition.attached_pic // 0) != 1
        ) |
        (.[$f] // "")
    '
}

# --- Main processing ---
echo
echo "🎬 Processing \"$FILE\""

streams_json=$("$FFMPEG/ffprobe" -v error -show_streams -of json "$FILE" </dev/null) || {
    echo "❌ ffprobe failed"
    exit 1
}

# Extract only audio/subtitle languages/titles to avoid misalignment.
# Titles have CR/LF flattened so every title stays on one line.

mapfile -t languages_audio < <(
    jqs -r '.streams[] | select(.codec_type=="audio") | .tags.language // "und"'
)

mapfile -t titles_audio < <(
    jqs -r '.streams[] | select(.codec_type=="audio") |
            (.tags.title // "" | gsub("[\r\n]+"; " "))'
)

# Extract audio profiles so Atmos / DTS-HD variants can be detected
# without affecting detection of any other audio codec.
mapfile -t profiles_audio < <(
    jqs -r '.streams[] | select(.codec_type=="audio") | .profile // ""'
)

mapfile -t languages_sub < <(
    jqs -r '.streams[] | select(.codec_type=="subtitle") | .tags.language // "und"'
)

mapfile -t titles_sub < <(
    jqs -r '.streams[] | select(.codec_type=="subtitle") |
            (.tags.title // "" | gsub("[\r\n]+"; " "))'
)

mapfile -t types < <(
    jqs -r '.streams[].codec_type'
)

mapfile -t codecs < <(
    jqs -r '.streams[].codec_name // ""'
)

# Per-stream disposition flags, indexed by ffprobe stream index.
mapfile -t attached_pics < <(
    jqs -r '.streams[] | (.disposition.attached_pic // 0)'
)

mapfile -t forced_flags < <(
    jqs -r '.streams[] | (.disposition.forced // 0)'
)

mapfile -t hearing_flags < <(
    jqs -r '.streams[] | (.disposition.hearing_impaired // 0)'
)

mapfile -t channels < <(
    jqs -r '
    .streams[] |
    if (.channels | type == "number") then
        .channels
    elif .channel_layout == "7.1" then
        8
    elif .channel_layout == "5.1" then
        6
    elif .channel_layout == "stereo" then
        2
    elif .channel_layout == "mono" then
        1
    else
        0
    end
    '
)

# ------------------------------------------------------------
# VIDEO INFORMATION
# ------------------------------------------------------------

# ffprobe reports embedded MKV cover art as a video stream with
# disposition.attached_pic=1. It is not a real Matroska video
# track, so exclude it from all video arrays.
mapfile -t video_indexes < <(
    jqs -r '
        .streams |
        to_entries[] |
        select(
            .value.codec_type=="video" and
            (.value.disposition.attached_pic // 0) != 1
        ) |
        .key
    '
)

mapfile -t video_codecs < <(video_field codec_name)
mapfile -t video_bit_depths < <(video_field bits_per_raw_sample)
mapfile -t video_pix_fmts < <(video_field pix_fmt)
mapfile -t video_color_transfers < <(video_field color_transfer)
mapfile -t video_color_prims < <(video_field color_primaries)

mapfile -t video_titles < <(
    jqs -r '
        .streams[] |
        select(
            .codec_type=="video" and
            (.disposition.attached_pic // 0) != 1
        ) |
        (.tags.title // "" | gsub("[\r\n]+"; " "))
    '
)

# mkvpropedit arguments.
#
# mkvpropedit track selectors are 1-based by track type:
#   track:v1, track:v2...
#   track:a1, track:a2...
#   track:s1, track:s2...
#
# The counters below remain 0-based to preserve the existing
# detection logic, so +1 is applied when creating selectors.
propedit_args=()
changed=0

audio_num=0
subtitle_num=0
video_num=0

for ((i=0;i<${#types[@]};i++)); do

    type="${types[$i]}"
    codec="${codecs[$i]}"
    ch="${channels[$i]}"

    # --------------------------------------------------------
    # Ignore embedded cover art.
    #
    # ffprobe reports attached MKV cover art as a video stream,
    # but mkvpropedit does not count it as track:vN.
    # --------------------------------------------------------

    if [[ "$type" == "video" && "${attached_pics[$i]}" == "1" ]]; then
        continue
    fi

    #
    # VIDEO
    #

    if [[ "$type" == "video" ]]; then

        video_codec="${video_codecs[$video_num]}"
        bit_depth="${video_bit_depths[$video_num]}"
        pix_fmt="${video_pix_fmts[$video_num]}"
        color_transfer="${video_color_transfers[$video_num]}"
        color_primaries="${video_color_prims[$video_num]}"

        old_title="$(trim_whitespace "${video_titles[$video_num]}")"

        video_display=$(video_codec_name "$video_codec")

        # Determine bit depth.
        if [[ "$bit_depth" == "12" ||
              "$pix_fmt" =~ (12le|12be|p12) ]]; then
            depth_display="12-bit"

        elif [[ "$bit_depth" == "10" ||
                "$pix_fmt" =~ (10le|10be|p010|yuv420p10|yuv422p10|yuv444p10) ]]; then
            depth_display="10-bit"

        else
            depth_display="8-bit"
        fi

        # Detect HDR format.
        hdr_display=""

        # Dolby Vision detection
        if jqs -e --argjson idx "${video_indexes[$video_num]}" \
            '.streams[$idx].side_data_list[]? |
             select(.side_data_type == "DOVI configuration record")' \
            >/dev/null 2>&1; then

            hdr_display="Dolby Vision"

        # HDR10+ detection.
        # NOTE: ffprobe -show_streams usually does not report HDR10+
        # dynamic metadata (it lives in per-frame side data), so this
        # branch rarely fires. Left in place because it is harmless.
        elif jqs -e --argjson idx "${video_indexes[$video_num]}" \
            '.streams[$idx].side_data_list[]? |
             select(
                (.side_data_type // "") |
                test("HDR10\\+|Dynamic HDR|HDR Dynamic Metadata"; "i")
             )' \
            >/dev/null 2>&1; then

            hdr_display="HDR10+"

        # HDR10 detection
        elif [[ "$color_transfer" == "smpte2084" &&
                "$color_primaries" == "bt2020" ]]; then

            hdr_display="HDR10"

        # Generic HDR detection
        elif [[ "$color_transfer" == "arib-std-b67" ]]; then

            hdr_display="HLG"

        elif [[ "$color_transfer" == "smpte2084" ]]; then

            hdr_display="HDR"
        fi

        # Build video title.
        if [[ -n "$hdr_display" ]]; then
            new_title="$video_display $hdr_display"
        else
            new_title="$video_display $depth_display"
        fi

        new_title="$(trim_whitespace "$new_title")"

        if [[ "$old_title" != "$new_title" ]]; then
            echo "🎞️ Video $video_num:"
            echo "   OLD: \"$old_title\""
            echo "   NEW: \"$new_title\""

            propedit_args+=(
                "--edit"
                "track:v$((video_num + 1))"
                "--set"
                "name=$new_title"
            )

            changed=1
        fi

        ((video_num++))
    fi

    #
    # AUDIO
    #

    if [[ "$type" == "audio" ]]; then

        lang="${languages_audio[$audio_num]}"
        old_title="$(trim_whitespace "${titles_audio[$audio_num]}")"
        profile="${profiles_audio[$audio_num]}"
        und_track=0

        if [[ "$lang" == "und" || -z "$lang" ]]; then
            inferred_lang="$(infer_lang_from_title "$old_title")"

            # Title names another language: do not call it English.
            if [[ -n "$inferred_lang" && "$inferred_lang" != "English" ]]; then
                echo "ℹ️ Audio $audio_num: language undefined, title \"$old_title\" says $inferred_lang - leaving it alone"
                ((audio_num++))
                continue
            fi

            und_track=1
            echo "🌐 Audio $audio_num language undefined - naming it \"$UND_LABEL\" (tag left as und)"
        fi

        if [[ "$und_track" -eq 1 ]]; then
            language_display="$UND_LABEL"
        else
            language_display=$(language_name "$lang")
        fi
        codec_display=$(audio_codec_display "$codec" "$profile")
        channel_display=$(channel_name "$ch")

        # Commentary detection.
        #
        # A commentary title that carries a name (anything left after
        # removing language, role, codec and channel words) is preserved
        # so multiple commentary tracks remain distinguishable.
        # An unnamed commentary is rebuilt as
        # "<Lang> <Role> Commentary <Codec> <Channels>".

        if is_commentary "$old_title"; then
            names_probe="${old_title//"$language_display"/}"
            names_probe="${names_probe//"$codec_display"/}"
            names_probe="${names_probe//"$channel_display"/}"
            commentary_name_text="$(commentary_names "$names_probe" 1)"

            if [[ -n "$commentary_name_text" ]]; then
                # Preserve the original named commentary title.
                new_title="$old_title"
            else
                commentary_text="$(commentary_role_label "$old_title")"
                new_title="$language_display $commentary_text $codec_display $channel_display"
            fi
        else
            new_title="$language_display $codec_display $channel_display"
        fi

        # Trim so an empty channel layout doesn't leave a trailing
        # space (which made the track look "changed" on every run).
        new_title="$(trim_whitespace "$new_title")"

        if [[ "$old_title" != "$new_title" ]]; then
            echo "🎧 Audio $audio_num:"
            echo "   OLD: \"$old_title\""
            echo "   NEW: \"$new_title\""

            if [[ "$codec_display" == *Atmos* ]]; then
                echo "   🔊 Dolby Atmos detected"
            fi

            propedit_args+=(
                "--edit"
                "track:a$((audio_num + 1))"
                "--set"
                "name=$new_title"
            )

            changed=1
        fi

        ((audio_num++))
    fi

    #
    # SUBTITLES
    #

    if [[ "$type" == "subtitle" ]]; then

        lang="${languages_sub[$subtitle_num]}"
        old_title="$(trim_whitespace "${titles_sub[$subtitle_num]}")"
        und_track=0

        if [[ "$lang" == "und" || -z "$lang" ]]; then
            inferred_lang="$(infer_lang_from_title "$old_title")"

            # Title names another language: do not call it English.
            if [[ -n "$inferred_lang" && "$inferred_lang" != "English" ]]; then
                echo "ℹ️ Subtitle $subtitle_num: language undefined, title \"$old_title\" says $inferred_lang - leaving it alone"
                ((subtitle_num++))
                continue
            fi

            und_track=1
            echo "🌐 Subtitle $subtitle_num language undefined - naming it \"$UND_LABEL\" (tag left as und)"
        fi

        if [[ "$und_track" -eq 1 ]]; then
            language_display="$UND_LABEL"
        else
            language_display=$(language_name "$lang")
        fi

        forced="${forced_flags[$i]}"
        hearing="${hearing_flags[$i]}"

        # --------------------------------------------------------
        # Subtitle title normalization mirrors convertsub 1.2.4.
        #
        # Commentary (role words and names are kept):
        #   English Commentary
        #   English Director Commentary
        #   English Director & Cast Commentary
        #   English Director Commentary - Harold Remis
        #   English Commentary - Harold Ramis and Judd Apatow
        #
        # Normal:
        #   English
        #
        # Forced:
        #   English (Forced)
        #
        # SDH (this script keeps and labels them; convertsub removes them):
        #   English SDH
        #
        # Commentary + SDH:
        #   English Commentary SDH
        #
        # Commentary + Forced:
        #   English Commentary (Forced)
        # --------------------------------------------------------

        if is_commentary "$old_title"; then
            commentary_text="$(commentary_role_label "$old_title")"
            new_title="$language_display $commentary_text"

            names_probe="${old_title//"$language_display"/}"
            commentary_name_text="$(commentary_names "$names_probe" 0)"

            if [[ -n "$commentary_name_text" ]]; then
                new_title+=" - $commentary_name_text"
            fi
        else
            new_title="$language_display"
        fi

        # Preserve SDH/CC/HI designation.
        if is_sdh "$old_title" "$hearing"; then
            new_title+=" SDH"
        fi

        # Match convertsub forced formatting.
        if [[ "$forced" == "1" ]]; then
            new_title+=" (Forced)"
        fi

        new_title="$(trim_whitespace "$new_title")"

        if [[ -z "$new_title" ]]; then
            new_title="$language_display"
        fi

        if [[ "$old_title" != "$new_title" ]]; then
            echo "💬 Subtitle $subtitle_num:"
            echo "   OLD: \"$old_title\""
            echo "   NEW: \"$new_title\""

            propedit_args+=(
                "--edit"
                "track:s$((subtitle_num + 1))"
                "--set"
                "name=$new_title"
            )

            changed=1
        fi

        ((subtitle_num++))
    fi

done

if [[ "$changed" -eq 1 ]]; then
    echo "🔄 Writing metadata update with mkvpropedit..."

    # Run with SIGINT/SIGTERM ignored so a cancel or Ctrl+C cannot kill
    # mkvpropedit in the middle of writing the file. The write is short.
    (
        trap '' INT TERM
        exec "$MKVPROPEDIT" "$FILE" "${propedit_args[@]}"
    ) </dev/null
    result=$?

    if [[ "$result" -eq 0 ]]; then
        echo "✅ Updated \"$FILE\""
        exit 0

    elif [[ "$result" -eq 1 ]]; then
        echo "⚠️ Updated \"$FILE\" with warnings"
        exit 0

    else
        echo "❌ Failed \"$FILE\""
        exit 1
    fi

else
    echo "✅ No changes needed"
    exit 0
fi
