#!/usr/bin/env bash
# Version 1.6.0-single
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
# 1.6.0-single:
#   - All track naming (audio and subtitles) now comes from the shared track
#     naming block, which is identical in every script (see
#     track-naming.sh). This script, convertsub.sh and eac3convertsingle.sh
#     therefore produce the same title for the same track and never rename
#     each other's work. check-naming.sh verifies the blocks match.
#   - Named audio commentary is now rebuilt like eac3convertsingle does:
#     "<Lang> <title as written> <Codec> <Channels>". Before, the old title
#     was kept as it was, with no codec or channels added.
#   - Channel names follow eac3convertsingle: 3.0, 4.0, 5.0 and 6.1 instead
#     of "3ch", "4ch", "5ch" and "7ch".
#   - The Matroska commentary flag is read for audio and subtitles: a track
#     flagged as commentary gets a commentary title even if its title does
#     not say so.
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
# Note: the naming block is shared. Edit track-naming.sh, copy the block into
# every script, and run check-naming.sh. Other scripts that name tracks must
# use the same block or they will fight this one.

FFMPEG="${FFMPEG:-/usr/bin}"
MKVPROPEDIT="${MKVPROPEDIT:-/usr/bin/mkvpropedit}"
# UND_LABEL (name for undefined-language tracks, default "English (und)") and
# AUDIO_PROFILE_DETAIL (1 = DTS-HD MA / HRA / DTS:X and TrueHD Atmos names,
# 0 = plain "DTS" / "Dolby TrueHD") live in the shared naming block below and
# can be overridden with environment variables. Changing either re-titles
# existing tracks the next time they are processed.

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
# --- Shared track naming rules (identical in every script) ---

# >>> TRACK NAMING BLOCK v1 >>>
# Shared track-naming rules. This block is IDENTICAL in every script that
# names tracks (convertsub.sh, mkv_metadata_normalize_single.sh,
# eac3convertsingle.sh, audiocleanupsingle.sh), so the scripts never rename
# each other's work. track-naming.sh is the source of truth: after editing
# it, copy the block into the scripts and run check-naming.sh.
#
# <Lang> is the language name, or UND_LABEL for an undefined (und) language.
#
#   Audio     <Lang> <Codec> <Channels>
#             <Lang> [<Role> ]Commentary <Codec> <Channels>
#             <Lang> <named commentary title as written> <Codec> <Channels>
#   Subtitle  <Lang>
#             <Lang> [<Role> ]Commentary[ - <Names>]
#             either of the above followed by " SDH" and/or " (Forced)"
#
# Callers pass the flags they read from the file (commentary, hearing
# impaired, forced). A track whose language is undefined but whose title
# names another language is "foreign" (TL_FOREIGN=1): callers leave its
# language tag and title alone.

UND_LABEL="${UND_LABEL:-English (und)}"

# 1 = distinguish DTS / DTS-HD MA / DTS-HD HRA / DTS:X and TrueHD Atmos
# 0 = plain "DTS" / "Dolby TrueHD"
AUDIO_PROFILE_DETAIL="${AUDIO_PROFILE_DETAIL:-1}"

# Trim leading/trailing whitespace without xargs (which breaks on quotes).
trim_whitespace() {
    local value="$1"

    value="${value#"${value%%[![:space:]]*}"}"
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

channel_name() {
    case "$1" in
        1)       echo "Mono" ;;
        2)       echo "Stereo" ;;
        3)       echo "3.0" ;;
        4)       echo "4.0" ;;
        5)       echo "5.0" ;;
        6)       echo "5.1" ;;
        7)       echo "6.1" ;;
        8)       echo "7.1" ;;
        0|"")    echo "" ;;
        *)       echo "${1}ch" ;;
    esac
}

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
    local profile="${2:-}"

    # E-AC-3 Atmos (always on).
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

# resolve_track_language "<language tag>" "<title>"
#
# Sets (globals, so it can be called without a subshell):
#   TL_DISPLAY   language label used in the title
#   TL_FOREIGN   1 if the tag is undefined but the title names another
#                language (callers leave such a track alone)
#   TL_INFERRED  the language named by the title, if any
#
# A defined tag gives its language name. An undefined tag (und or empty)
# gives UND_LABEL, so you can see the track was never tagged English; the
# tag itself is never rewritten.
resolve_track_language() {
    local lang="${1,,}"
    local title="$2"
    local base="${lang%%[-_]*}"

    TL_FOREIGN=0
    TL_INFERRED=""

    if [[ -z "$base" || "$base" == "und" ]]; then
        TL_INFERRED="$(infer_lang_from_title "$title")"

        if [[ -n "$TL_INFERRED" && "$TL_INFERRED" != "English" ]]; then
            TL_FOREIGN=1
            TL_DISPLAY="$TL_INFERRED"
        else
            TL_DISPLAY="$UND_LABEL"
        fi
    else
        TL_DISPLAY="$(language_name "$lang")"
    fi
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

# Prints whatever is left of a commentary title after removing the track's
# own language label, role, SDH and boilerplate words, i.e. the person's
# name(s).
#   "Commentary by Director Harold Remis"            -> "Harold Remis"
#   "Commentary with Harold Ramis and Judd Apatow"   -> "Harold Ramis and Judd Apatow"
#   "English Director Commentary"                    -> ""
#
# commentary_names "<title>" [audio 0/1] ["<language label>"]
#   audio=1 additionally ignores codec and channel words, so a title this
#   family of scripts generated earlier ("English Commentary Dolby Digital
#   Stereo") is not mistaken for a named commentary.
#   The language label ("English (und)", "Japanese", ...) is the track's own;
#   only its words are removed, so a name like "Mark French" survives on an
#   English track.
commentary_names() {
    local title="$1"
    local audio="${2:-0}"
    local lang_disp="${3:-}"
    local t w lw core own
    local words=()
    local out=()
    # Kept in a variable: a literal "}" inside the bracket expression
    # would otherwise terminate the ${...//.../...} expansion early.
    local seps='[][(){}:,;]'

    # Words of the track's own language label, e.g. "English (und)" ->
    # english, und (plus "eng").
    own="$(norm_words "$lang_disp") und "
    [[ "$own" == *" english "* ]] && own+="eng "

    # Brackets and similar become spaces; hyphens inside names survive.
    t="${title//$seps/ }"
    read -ra words <<< "$t"

    for w in ${words[@]+"${words[@]}"}; do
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

        # The track's own language label.
        [[ "$own" == *" $core "* ]] && continue

        case "$core" in
            audio|track|cut|commentary|commentaries|commentator|\
            commentators|comments|by|with|featuring|feat|the|\
            forced|default|subtitle|subtitles|sub|subs|pgs|\
            director|directors|cast|producer|producers|writer|writers|\
            screenwriter|screenwriters|filmmaker|filmmakers|composer|\
            composers|cinematographer|cinematographers|editor|editors|\
            sdh|cc|hi|hearing|impaired|deaf|closed|caption|captions)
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

    printf '%s' "${out[*]:-}"
}

# build_audio_title "<current title>" "<language label>" "<codec label>" \
#                   "<channel label>" [commentary flag 0/1]
#
# The current title is reduced to its "core" by stripping a leading
# language label and trailing codec/channel text (from this family of
# scripts or another tool), so running any script twice, or running the
# scripts in any order, gives the same title.
#
#   * Commentary that carries a name is kept as written:
#       "Commentary by Director Harold Remis"
#           -> "<Lang> Commentary by Director Harold Remis <Codec> <Ch>"
#       "Director Commentary - Harold Remis"
#           -> "<Lang> Director Commentary - Harold Remis <Codec> <Ch>"
#   * Unnamed commentary becomes "<Lang> [Role] Commentary <Codec> <Ch>".
#   * A track flagged as commentary whose title does not say so becomes
#     "<Lang> Commentary[ - <Names>] <Codec> <Ch>".
#   * Everything else becomes "<Lang> <Codec> <Ch>".
build_audio_title() {
    local title="$1" lang_disp="$2" codec_disp="$3" ch_disp="$4"
    local comment_flag="${5:-0}"
    local core pfx alt suffix_re codec_re ch_re names result

    codec_re='(Dolby[[:space:]]+(Digital([[:space:]]+Plus)?|TrueHD)([[:space:]]+Atmos)?|DTS(-HD[[:space:]]+(MA|HRA)|:X)?|AAC|Opus|FLAC|PCM|Vorbis|MP[23])'
    ch_re='(Mono|Stereo|[0-9]+\.[0-9]|[0-9]+ch)'
    suffix_re="^(.*[^[:space:]])[[:space:]]+(${codec_re}([[:space:]]+${ch_re})?|${ch_re})\$"

    core="$(trim_whitespace "$title")"

    shopt -s nocasematch

    pfx="${lang_disp} "
    if [[ "${core,,}" == "${pfx,,}"* ]]; then
        core="$(trim_whitespace "${core:${#pfx}}")"
    elif [[ "$lang_disp" == *" ("* ]]; then
        # e.g. "English (und)": also accept a plain "English " prefix.
        alt="${lang_disp%% (*} "
        if [[ "${core,,}" == "${alt,,}"* ]]; then
            core="$(trim_whitespace "${core:${#alt}}")"
        fi
    fi

    # Strip codec/channel suffixes repeatedly: the pattern is greedy, so
    # "... DTS-HD MA 5.1" loses "5.1" first and "DTS-HD MA" on the next
    # pass. The current codec label is also stripped literally, which
    # covers codec names the pattern does not know.
    while :; do
        if [[ "$core" =~ $suffix_re ]]; then
            core="$(trim_whitespace "${BASH_REMATCH[1]}")"
        elif [[ -n "$codec_disp" && "${core,,}" == *" ${codec_disp,,}" ]]; then
            core="$(trim_whitespace "${core:0:$(( ${#core} - ${#codec_disp} - 1 ))}")"
        else
            break
        fi
    done

    shopt -u nocasematch

    if is_commentary "$core"; then
        names="$(commentary_names "$core" 1 "$lang_disp")"

        if [[ -n "$names" ]]; then
            result="$lang_disp $core $codec_disp $ch_disp"
        else
            result="$lang_disp $(commentary_role_label "$core") $codec_disp $ch_disp"
        fi
    elif [[ "$comment_flag" == "1" ]]; then
        # Flagged as commentary in the file, but the title does not say so.
        names="$(commentary_names "$core" 1 "$lang_disp")"

        if [[ -n "$names" ]]; then
            result="$lang_disp Commentary - $names $codec_disp $ch_disp"
        else
            result="$lang_disp Commentary $codec_disp $ch_disp"
        fi
    else
        result="$lang_disp $codec_disp $ch_disp"
    fi

    trim_whitespace "$result"
}

# build_subtitle_title "<current title>" "<language label>" \
#                      "<hearing impaired flag 0/1>" "<forced flag 0/1>" \
#                      [commentary flag 0/1]
#
#   English
#   English Commentary
#   English Director & Cast Commentary - Harold Remis
#   English SDH
#   English Commentary SDH
#   English (Forced)
build_subtitle_title() {
    local title="$1" lang_disp="$2" hearing="$3" forced="$4"
    local comment_flag="${5:-0}"
    local result names

    if is_commentary "$title" || [[ "$comment_flag" == "1" ]]; then
        result="$lang_disp $(commentary_role_label "$title")"

        names="$(commentary_names "$title" 0 "$lang_disp")"
        if [[ -n "$names" ]]; then
            result+=" - $names"
        fi
    else
        result="$lang_disp"
    fi

    # Preserve SDH/CC/HI designation.
    if is_sdh "$title" "$hearing"; then
        result+=" SDH"
    fi

    if [[ "$forced" == "1" ]]; then
        result+=" (Forced)"
    fi

    trim_whitespace "$result"
}
# <<< TRACK NAMING BLOCK v1 <<<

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

mapfile -t comment_flags < <(
    jqs -r '.streams[] | (.disposition.comment // 0)'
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

        # Language label (UND_LABEL for an undefined language; the tag
        # itself is never changed). A track whose language is undefined but
        # whose title names another language is left completely alone.
        resolve_track_language "$lang" "$old_title"

        if (( TL_FOREIGN )); then
            echo "ℹ️ Audio $audio_num: language undefined, title \"$old_title\" says $TL_INFERRED - leaving it alone"
            ((audio_num++))
            continue
        fi

        language_display="$TL_DISPLAY"
        codec_display=$(audio_codec_display "$codec" "$profile")
        channel_display=$(channel_name "$ch")

        # Same builder as eac3convertsingle.sh, so the two scripts never
        # rename each other's work. Named commentary keeps its text.
        new_title=$(build_audio_title "$old_title" "$language_display" "$codec_display" "$channel_display" "${comment_flags[$i]}")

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

        # Language label (UND_LABEL for an undefined language; the tag
        # itself is never changed). A track whose language is undefined but
        # whose title names another language is left completely alone.
        resolve_track_language "$lang" "$old_title"

        if (( TL_FOREIGN )); then
            echo "ℹ️ Subtitle $subtitle_num: language undefined, title \"$old_title\" says $TL_INFERRED - leaving it alone"
            ((subtitle_num++))
            continue
        fi

        language_display="$TL_DISPLAY"

        forced="${forced_flags[$i]}"
        hearing="${hearing_flags[$i]}"

        # Same builder as convertsub.sh (this script keeps SDH tracks and
        # labels them " SDH"; convertsub removes them):
        #   English | English Commentary | English Director Commentary - Name
        #   English SDH | English (Forced) | English Commentary SDH ...
        new_title=$(build_subtitle_title "$old_title" "$language_display" "$hearing" "$forced" "${comment_flags[$i]}")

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
