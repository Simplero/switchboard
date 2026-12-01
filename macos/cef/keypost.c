// keypost: real key events (CGEvent) to one process, for the browser's key checks (keyqa.py).
// It runs on the QA machine only, never on a Mac where a person works.
//
//   keypost PID KEY [KEY ...]
//   KEY: modifiers and one key, joined by "+": cmd+c, shift+opt+cmd+v, opt+left, tab, return,
//        esc, delete, up, down, left, right, home, end. "text:abc" types the letters.
//   keypost --char KEY   prints the key code the current layout uses for the key (no event).
//
// Letters and signs get the key code of the current keyboard layout (Dvorak too), as a real
// keyboard sends them. The key goes to the process with CGEventPostToPid.
//
// Build: clang -O2 -o keypost keypost.c -framework ApplicationServices -framework Carbon

#include <ApplicationServices/ApplicationServices.h>
#include <Carbon/Carbon.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

static const struct { const char* name; CGKeyCode code; } named[] = {
    {"return", 36}, {"enter", 36}, {"tab", 48}, {"space", 49}, {"delete", 51}, {"backspace", 51},
    {"esc", 53}, {"escape", 53}, {"left", 123}, {"right", 124}, {"down", 125}, {"up", 126},
    {"home", 115}, {"end", 119}, {"pageup", 116}, {"pagedown", 121}, {"fwddelete", 117},
};

/// The key code that types `ch` (without modifiers) on the current layout, or -1.
static int codeFor(UniChar ch) {
  TISInputSourceRef src = TISCopyCurrentKeyboardLayoutInputSource();
  if (!src) return -1;
  CFDataRef data = (CFDataRef)TISGetInputSourceProperty(src, kTISPropertyUnicodeKeyLayoutData);
  if (!data) { CFRelease(src); return -1; }
  const UCKeyboardLayout* layout = (const UCKeyboardLayout*)CFDataGetBytePtr(data);
  int found = -1;
  // Keypad keys (65…92) last: "+" is ⇧= as a person types it, not the keypad's +.
  for (int pass = 0; pass < 4 && found < 0; pass++) {
    int shift = pass & 1, keypad = pass >> 1;
    for (int code = 0; code < 128; code++) {
      if ((code >= 65 && code <= 92) != keypad) continue;
      UInt32 dead = 0;
      UniChar out[4];
      UniCharCount len = 0;
      UInt32 mods = shift ? (shiftKey >> 8) & 0xFF : 0;
      if (UCKeyTranslate(layout, code, kUCKeyActionDown, mods, LMGetKbdType(), kUCKeyTranslateNoDeadKeysBit,
                         &dead, 4, &len, out) == noErr && len == 1 && out[0] == ch) {
        found = code | (shift ? 0x100 : 0);
        break;
      }
    }
  }
  CFRelease(src);
  return found;
}

static void post(pid_t pid, CGKeyCode code, CGEventFlags flags, UniChar* text, int textLen) {
  CGEventSourceRef s = CGEventSourceCreate(kCGEventSourceStateHIDSystemState);
  for (int down = 1; down >= 0; down--) {
    CGEventRef e = CGEventCreateKeyboardEvent(s, code, down);
    CGEventSetFlags(e, flags);
    if (text && textLen) CGEventKeyboardSetUnicodeString(e, textLen, text);
    CGEventPostToPid(pid, e);
    CFRelease(e);
    usleep(15000);
  }
  if (s) CFRelease(s);
}

static int parse(const char* spec, CGKeyCode* code, CGEventFlags* flags) {
  char buf[128];
  strncpy(buf, spec, sizeof buf - 1);
  buf[sizeof buf - 1] = 0;
  *flags = 0;
  char* key = buf;
  // "+" alone, or ending in "++", is the plus key.
  char* p;
  while ((p = strchr(key, '+')) && p[1] != 0) {
    *p = 0;
    if (!strcmp(key, "cmd")) *flags |= kCGEventFlagMaskCommand;
    else if (!strcmp(key, "shift")) *flags |= kCGEventFlagMaskShift;
    else if (!strcmp(key, "opt") || !strcmp(key, "alt")) *flags |= kCGEventFlagMaskAlternate;
    else if (!strcmp(key, "ctrl")) *flags |= kCGEventFlagMaskControl;
    else { fprintf(stderr, "unknown modifier %s\n", key); return 0; }
    key = p + 1;
  }
  for (size_t i = 0; i < sizeof named / sizeof named[0]; i++)
    if (!strcmp(key, named[i].name)) {
      *code = named[i].code;
      if (*code >= 115) *flags |= kCGEventFlagMaskSecondaryFn;
      if (*code >= 123) *flags |= kCGEventFlagMaskNumericPad;
      return 1;
    }
  if (strlen(key) != 1) { fprintf(stderr, "unknown key %s\n", key); return 0; }
  int c = codeFor((UniChar)key[0]);
  if (c < 0) { fprintf(stderr, "no key types %s on this layout\n", key); return 0; }
  *code = (CGKeyCode)(c & 0xFF);
  if (c & 0x100) *flags |= kCGEventFlagMaskShift;
  return 1;
}

int main(int argc, char** argv) {
  if (argc == 3 && !strcmp(argv[1], "--char")) {
    CGKeyCode code;
    CGEventFlags flags;
    if (!parse(argv[2], &code, &flags)) return 1;
    printf("%d %llx\n", code, (unsigned long long)flags);
    return 0;
  }
  if (argc < 3) { fprintf(stderr, "keypost PID KEY [KEY ...]\n"); return 2; }
  pid_t pid = (pid_t)atoi(argv[1]);
  for (int i = 2; i < argc; i++) {
    if (!strncmp(argv[i], "text:", 5)) {
      for (const char* t = argv[i] + 5; *t; t++) {
        char one[2] = {*t, 0};
        CGKeyCode code;
        CGEventFlags flags;
        if (!parse(one, &code, &flags)) return 1;
        UniChar u = (UniChar)*t;
        post(pid, code, flags, &u, 1);
      }
      continue;
    }
    CGKeyCode code;
    CGEventFlags flags;
    if (!parse(argv[i], &code, &flags)) return 1;
    post(pid, code, flags, NULL, 0);
    usleep(60000);
  }
  return 0;
}
