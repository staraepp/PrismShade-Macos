#include "PSFXKeys.h"

uint32_t ps_fx_virtual_key_from_mac(uint16_t mac_key_code) {
   switch (mac_key_code) {
      case 0x00: return 0x41;  // A
      case 0x0B: return 0x42;  // B
      case 0x08: return 0x43;  // C
      case 0x02: return 0x44;  // D
      case 0x0E: return 0x45;  // E
      case 0x03: return 0x46;  // F
      case 0x05: return 0x47;  // G
      case 0x04: return 0x48;  // H
      case 0x22: return 0x49;  // I
      case 0x26: return 0x4A;  // J
      case 0x28: return 0x4B;  // K
      case 0x25: return 0x4C;  // L
      case 0x2E: return 0x4D;  // M
      case 0x2D: return 0x4E;  // N
      case 0x1F: return 0x4F;  // O
      case 0x23: return 0x50;  // P
      case 0x0C: return 0x51;  // Q
      case 0x0F: return 0x52;  // R
      case 0x01: return 0x53;  // S
      case 0x11: return 0x54;  // T
      case 0x20: return 0x55;  // U
      case 0x09: return 0x56;  // V
      case 0x0D: return 0x57;  // W
      case 0x07: return 0x58;  // X
      case 0x10: return 0x59;  // Y
      case 0x06: return 0x5A;  // Z

      case 0x1D: return 0x30;  // 0
      case 0x12: return 0x31;  // 1
      case 0x13: return 0x32;  // 2
      case 0x14: return 0x33;  // 3
      case 0x15: return 0x34;  // 4
      case 0x17: return 0x35;  // 5
      case 0x16: return 0x36;  // 6
      case 0x1A: return 0x37;  // 7
      case 0x1C: return 0x38;  // 8
      case 0x19: return 0x39;  // 9

      case 0x7A: return 0x70;  // F1
      case 0x78: return 0x71;  // F2
      case 0x63: return 0x72;  // F3
      case 0x76: return 0x73;  // F4
      case 0x60: return 0x74;  // F5
      case 0x61: return 0x75;  // F6
      case 0x62: return 0x76;  // F7
      case 0x64: return 0x77;  // F8
      case 0x65: return 0x78;  // F9
      case 0x6D: return 0x79;  // F10
      case 0x67: return 0x7A;  // F11
      case 0x6F: return 0x7B;  // F12
      case 0x69: return 0x7C;  // F13
      case 0x6B: return 0x7D;  // F14
      case 0x71: return 0x7E;  // F15
      case 0x6A: return 0x7F;  // F16
      case 0x40: return 0x80;  // F17
      case 0x4F: return 0x81;  // F18
      case 0x50: return 0x82;  // F19
      case 0x5A: return 0x83;  // F20

      case 0x31: return 0x20;  // Space
      case 0x24: return 0x0D;  // Return
      case 0x4C: return 0x0D;  // keypad Enter, as Windows reports it
      case 0x30: return 0x09;  // Tab
      case 0x35: return 0x1B;  // Escape
      case 0x33: return 0x08;  // Delete, the Mac's Backspace
      case 0x75: return 0x2E;  // forward Delete
      case 0x72: return 0x2D;  // Help sits where Insert does
      case 0x73: return 0x24;  // Home
      case 0x77: return 0x23;  // End
      case 0x74: return 0x21;  // Page Up
      case 0x79: return 0x22;  // Page Down
      case 0x7B: return 0x25;  // Left
      case 0x7E: return 0x26;  // Up
      case 0x7C: return 0x27;  // Right
      case 0x7D: return 0x28;  // Down
      case 0x47: return 0x0C;  // keypad Clear

      case 0x52: return 0x60;  // keypad 0
      case 0x53: return 0x61;  // keypad 1
      case 0x54: return 0x62;  // keypad 2
      case 0x55: return 0x63;  // keypad 3
      case 0x56: return 0x64;  // keypad 4
      case 0x57: return 0x65;  // keypad 5
      case 0x58: return 0x66;  // keypad 6
      case 0x59: return 0x67;  // keypad 7
      case 0x5B: return 0x68;  // keypad 8
      case 0x5C: return 0x69;  // keypad 9
      case 0x43: return 0x6A;  // keypad *
      case 0x45: return 0x6B;  // keypad +
      case 0x4E: return 0x6D;  // keypad -
      case 0x41: return 0x6E;  // keypad .
      case 0x4B: return 0x6F;  // keypad /

      case 0x29: return 0xBA;  // ;
      case 0x18: return 0xBB;  // =
      case 0x2B: return 0xBC;  // ,
      case 0x1B: return 0xBD;  // -
      case 0x2F: return 0xBE;  // .
      case 0x2C: return 0xBF;  // /
      case 0x32: return 0xC0;  // `
      case 0x21: return 0xDB;  // [
      case 0x2A: return 0xDC;  // backslash
      case 0x1E: return 0xDD;  // ]
      case 0x27: return 0xDE;  // '
      case 0x0A: return 0xE2;  // the ISO key beside the left Shift

      case 0x38: return 0xA0;  // left Shift
      case 0x3C: return 0xA1;  // right Shift
      case 0x3B: return 0xA2;  // left Control
      case 0x3E: return 0xA3;  // right Control
      case 0x3A: return 0xA4;  // left Option, Windows' Alt
      case 0x3D: return 0xA5;  // right Option
      case 0x37: return 0x5B;  // left Command, Windows' Windows key
      case 0x36: return 0x5C;  // right Command
      case 0x39: return 0x14;  // Caps Lock

      default: return 0;
   }
}
