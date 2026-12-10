#pragma once

// The Material Icons (Outlined) glyphs the overlay draws, as UTF-8, named for what they show. The
// names the ReShade views used before Material 3 (SEARCH, OK, CANCEL, ...) keep their meaning. The font
// atlas bakes exactly the code points in kPSIconCodepoints, so a new icon is added in both places.
// The code point of each is in third_party/materialicons/MaterialIconsOutlined-Regular.codepoints.
#define PS_ICON_SEARCH "\xEE\xA2\xB6"  // search U+E8B6
#define PS_ICON_OK "\xEE\x97\x8A"  // check U+E5CA
#define PS_ICON_CANCEL "\xEE\x97\x8D"  // close U+E5CD
#define PS_ICON_FILE "\xEE\xA1\xB3"  // description U+E873
#define PS_ICON_REFRESH "\xEE\x97\x95"  // refresh U+E5D5
#define PS_ICON_PENCIL "\xEE\x8F\x89"  // edit U+E3C9
#define PS_ICON_STOP "\xEE\x81\x87"  // stop U+E047
#define PS_ICON_PLUS "\xEE\x85\x85"  // add U+E145
#define PS_ICON_MINUS "\xEE\x85\x9B"  // remove U+E15B
#define PS_ICON_FLOPPY "\xEE\x85\xA1"  // save U+E161
#define PS_ICON_UNDO "\xEE\x85\xA6"  // undo U+E166
#define PS_ICON_FOLDER "\xEE\x8B\x87"  // folder U+E2C7
#define PS_ICON_FOLDER_OPEN "\xEE\x8B\x88"  // folder_open U+E2C8
#define PS_ICON_FILE_IMAGE "\xEE\x8F\xB4"  // image U+E3F4
#define PS_ICON_FILE_CODE "\xEE\xA1\xAF"  // code U+E86F
#define PS_ICON_HOME "\xEE\xA2\x8A"  // home U+E88A
#define PS_ICON_SETTINGS "\xEE\xA2\xB8"  // settings U+E8B8
#define PS_ICON_TUNE "\xEE\x90\xA9"  // tune U+E429
#define PS_ICON_INFO "\xEE\xA2\x8E"  // info U+E88E
#define PS_ICON_RECORD "\xEE\x81\xA1"  // fiber_manual_record U+E061
#define PS_ICON_PALETTE "\xEE\x90\x8A"  // palette U+E40A
#define PS_ICON_CHART "\xEE\x89\xAB"  // bar_chart U+E26B
#define PS_ICON_LOG "\xEE\xBD\x82"  // article U+EF42
#define PS_ICON_EXPAND "\xEE\x97\x8F"  // expand_more U+E5CF
#define PS_ICON_COLLAPSE "\xEE\x97\x8E"  // expand_less U+E5CE
#define PS_ICON_CHEVRON_LEFT "\xEE\x97\x8B"  // chevron_left U+E5CB
#define PS_ICON_CHEVRON "\xEE\x97\x8C"  // chevron_right U+E5CC
#define PS_ICON_WARNING "\xEE\x80\x82"  // warning U+E002
#define PS_ICON_PLAY "\xEE\x80\xB7"  // play_arrow U+E037
#define PS_ICON_PAUSE "\xEE\x80\xB4"  // pause U+E034
#define PS_ICON_EFFECTS "\xEE\x99\x9F"  // auto_awesome U+E65F
#define PS_ICON_DELETE "\xEE\xA1\xB2"  // delete U+E872
#define PS_ICON_COPY "\xEE\x85\x8D"  // content_copy U+E14D
#define PS_ICON_RESTORE "\xEF\x81\x93"  // restart_alt U+F053
#define PS_ICON_KEYBOARD "\xEE\x8C\x92"  // keyboard U+E312
#define PS_ICON_VISIBLE "\xEE\xA3\xB4"  // visibility U+E8F4
#define PS_ICON_HIDDEN "\xEE\xA3\xB5"  // visibility_off U+E8F5

inline constexpr unsigned short kPSIconCodepoints[] = {
   0xE8B6, 0xE5CA, 0xE5CD, 0xE873, 0xE5D5, 0xE3C9, 0xE047, 0xE145, 0xE15B, 0xE161, 0xE166, 0xE2C7, 0xE2C8,
   0xE3F4, 0xE86F, 0xE88A, 0xE8B8, 0xE429, 0xE88E, 0xE061, 0xE40A, 0xE26B, 0xEF42, 0xE5CF, 0xE5CE, 0xE5CC, 0xE5CB,
   0xE002, 0xE037, 0xE034, 0xE65F, 0xE872, 0xE14D, 0xF053, 0xE312, 0xE8F4, 0xE8F5,
};
