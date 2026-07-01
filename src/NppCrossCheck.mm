// NppCrossCheck — macOS port
// Original Windows plugin: "NppCrossCheck" by Pablo Lopez (GPLv2).
// https://github.com/pablo-code14/NppCrossCheck
//
// Compares two whitespace-separated lists in the current document and appends
// three result sections — COMMON, LIST 1 ONLY, LIST 2 ONLY — to the end of the
// document. The two input lists are the document's first two blank-line-
// separated blocks. Comparison is case-insensitive; duplicate counts are shown
// with leading zeros so repeats stand out.
//
// The comparison/formatting logic is ported verbatim from the Windows source
// (PluginDefinition.cpp). Only the platform layer changes:
//   ::SendMessage(scintilla, …)      → nppData._sendMessage(sci, …)
//   ::SendMessage(nppHandle, NPPM_…) → nppData._sendMessage(nppData._nppHandle, …)
//   MessageBox (debug only)          → NSAlert
// The current Scintilla view is resolved via NPPM_GETCURRENTSCINTILLA, exactly
// as on Windows (which==0 → main, which==1 → second).
//
// UI: a single Plugins-menu command ("CrossCheck"). No dialog, no toolbar icon
// (the Windows plugin defines neither). Shortcut Alt+L on Windows maps to
// Option+L on macOS (no Cmd-key collision) and is preserved.

#include "NppPluginInterfaceMac.h"
#include "Scintilla.h"
#import <Cocoa/Cocoa.h>

#include <algorithm>
#include <cctype>
#include <cstring>
#include <iomanip>
#include <sstream>
#include <string>
#include <unordered_map>
#include <unordered_set>
#include <vector>

// Line ending used for all appended output (matches the Windows original).
static const std::string newLine = "\r\n";

static const char *PLUGIN_NAME = "NppCrossCheck";
static const int nbFunc = 3;   // CrossCheck | (sep) | About

namespace {

NppData nppData;
FuncItem funcItem[nbFunc];
ShortcutKey gShortcut;   // backing storage for the Option+L shortcut

struct ItemStats {
    std::string displayItem;
    int appearancesInList1 = 0;
    int appearancesInList2 = 0;
};

// ── platform helper: resolve + message the current Scintilla view ────────────
NppHandle currentScintilla() {
    int which = -1;
    nppData._sendMessage(nppData._nppHandle, NPPM_GETCURRENTSCINTILLA, 0,
                         (intptr_t)&which);
    return (which == 0) ? nppData._scintillaMainHandle
         : (which == 1) ? nppData._scintillaSecondHandle
                        : nppData._scintillaMainHandle;
}

intptr_t sci(NppHandle h, uint32_t msg, uintptr_t wp = 0, intptr_t lp = 0) {
    return nppData._sendMessage(h, msg, wp, lp);
}

// ── ported string helpers (verbatim semantics) ──────────────────────────────
std::string trimRight(std::string s) {
    while (!s.empty()) {
        const char ch = s.back();
        if (ch == '\0' || ch == '\r' || ch == '\n' || ch == ' ' || ch == '\t')
            s.pop_back();
        else
            break;
    }
    return s;
}

std::string toLowerCopy(const std::string& s) {
    std::string out = s;
    for (char& ch : out)
        ch = static_cast<char>(std::tolower(static_cast<unsigned char>(ch)));
    return out;
}

bool lessIgnoreCase(const std::string& a, const std::string& b) {
    const size_t minSize = (a.size() < b.size()) ? a.size() : b.size();
    for (size_t i = 0; i < minSize; ++i) {
        const unsigned char ca =
            static_cast<unsigned char>(std::tolower(static_cast<unsigned char>(a[i])));
        const unsigned char cb =
            static_cast<unsigned char>(std::tolower(static_cast<unsigned char>(b[i])));
        if (ca < cb) return true;
        if (ca > cb) return false;
    }
    return a.size() < b.size();
}

std::string formatOneCountLine(int count, const std::string& item) {
    std::ostringstream oss;
    oss << "";
    if (count == 1) {
        oss << "  " << std::setw(1) << std::setfill('0') << count << "   " << item;
    } else {
        oss << " " << std::setw(2) << std::setfill('0') << count << "   " << item;
    }
    return oss.str();
}

std::string formatTwoCountLine(int count1, int count2, const std::string& item) {
    std::ostringstream oss;
    oss << "";
    if (count1 == 1) {
        oss << "  " << std::setw(1) << std::setfill('0') << count1;
    } else {
        oss << " " << std::setw(2) << std::setfill('0') << count1;
    }
    if (count2 == 1) {
        oss << "   " << std::setw(1) << std::setfill('0') << count2;
    } else {
        oss << "  " << std::setw(2) << std::setfill('0') << count2;
    }
    oss << "   " << item;
    return oss.str();
}

std::string formatSectionHeaderCommon(size_t count) {
    std::ostringstream oss;
    oss << "\r\n\r\n=====================\r\n"
        << "     COMMON (" << count << ')'
        << "\r\n====================="
        << "\r\n L1  L2"
        << "\r\n---------";
    return oss.str();
}

std::string formatSectionHeaderSingle(const std::string& title, size_t count) {
    std::ostringstream oss;
    oss << "\r\n\r\n=====================\r\n"
        << title << " (" << count << ')'
        << "\r\n====================="
        << "\r\n  #"
        << "\r\n-----";
    return oss.str();
}

// ── ported Scintilla I/O (verbatim semantics) ───────────────────────────────
// SCI_GETLINE writes exactly SCI_LINELENGTH bytes and does NOT null-terminate;
// the buffer is sized to exactly `len`, matching the Windows original.
void readLine(NppHandle s, size_t lineNumber, std::string& buffer) {
    const int len = static_cast<int>(sci(s, SCI_LINELENGTH, lineNumber, 0));
    if (len <= 0) {
        buffer.clear();
        return;
    }
    buffer.resize(static_cast<size_t>(len), '\0');
    sci(s, SCI_GETLINE, lineNumber, reinterpret_cast<intptr_t>(buffer.data()));
}

void writeTextIntoCurrentScintilla(NppHandle s, const std::string& text) {
    const std::string textWithNewLine = text + newLine;
    sci(s, SCI_APPENDTEXT, static_cast<uintptr_t>(textWithNewLine.size()),
        reinterpret_cast<intptr_t>(textWithNewLine.c_str()));
    sci(s, SCI_SETSEL, static_cast<uintptr_t>(-1), static_cast<intptr_t>(-1));
}

void writeTextArrayIntoCurrentScintilla_lineByLine(NppHandle s,
                                                   const std::vector<std::string>& lines) {
    for (const std::string& line : lines) {
        const std::string text = line + newLine;
        sci(s, SCI_APPENDTEXT, static_cast<uintptr_t>(text.size()),
            reinterpret_cast<intptr_t>(text.c_str()));
    }
    sci(s, SCI_SETSEL, static_cast<uintptr_t>(-1), static_cast<intptr_t>(-1));
}

std::vector<std::string> sortArray(const std::vector<std::string>& v) {
    std::vector<std::string> sorted = v;
    std::sort(sorted.begin(), sorted.end(), lessIgnoreCase);
    return sorted;
}

// Skip leading blank lines, then collect a run of non-blank lines (one "list").
std::vector<std::string> readNonEmptyBlock(NppHandle s, size_t& line_no, size_t lineCount) {
    std::vector<std::string> lines;
    std::string line;

    while (line_no < lineCount) {
        readLine(s, line_no, line);
        line = trimRight(line);
        if (!line.empty()) break;
        ++line_no;
    }

    while (line_no < lineCount) {
        readLine(s, line_no, line);
        line = trimRight(line);
        if (line.empty()) break;
        lines.push_back(line);
        ++line_no;
    }

    return lines;
}

// ── command ──────────────────────────────────────────────────────────────────
void compareLists() {
    @autoreleasepool {
        NppHandle s = currentScintilla();
        if (!s) return;

        const size_t lineCount = static_cast<size_t>(sci(s, SCI_GETLINECOUNT, 0, 0));
        size_t line_no = 0;

        // Build the two user-defined lists (blank-line separated blocks).
        const std::vector<std::string> list1 = readNonEmptyBlock(s, line_no, lineCount);
        const std::vector<std::string> list2 = readNonEmptyBlock(s, line_no, lineCount);

        // Sort copies (case-insensitive) to drive a stable output order.
        const std::vector<std::string> list1Sorted = sortArray(list1);
        const std::vector<std::string> list2Sorted = sortArray(list2);

        // Map every item (lower-cased key) → appearance counts in each list.
        std::unordered_map<std::string, ItemStats> itemsTable;
        itemsTable.reserve(list1.size() + list2.size());

        for (const std::string& item : list1) {
            ItemStats& stats = itemsTable[toLowerCopy(item)];
            if (stats.displayItem.empty()) stats.displayItem = item;
            ++stats.appearancesInList1;
        }
        for (const std::string& item : list2) {
            ItemStats& stats = itemsTable[toLowerCopy(item)];
            if (stats.displayItem.empty()) stats.displayItem = item;
            ++stats.appearancesInList2;
        }

        // Stable ordered key list: list1 (sorted) first, then list2's extras.
        std::vector<std::string> orderedKeys;
        orderedKeys.reserve(itemsTable.size());
        std::unordered_set<std::string> seenKeys;
        seenKeys.reserve(itemsTable.size());

        for (const std::string& item : list1Sorted) {
            const std::string key = toLowerCopy(item);
            if (seenKeys.insert(key).second) orderedKeys.push_back(key);
        }
        for (const std::string& item : list2Sorted) {
            const std::string key = toLowerCopy(item);
            if (seenKeys.insert(key).second) orderedKeys.push_back(key);
        }

        std::vector<std::string> list1Only, list2Only, listCommon;
        list1Only.reserve(itemsTable.size());
        list2Only.reserve(itemsTable.size());
        listCommon.reserve(itemsTable.size());

        for (const std::string& key : orderedKeys) {
            const ItemStats& stats = itemsTable.at(key);

            if (stats.appearancesInList1 > 0 && stats.appearancesInList2 == 0)
                list1Only.push_back(formatOneCountLine(stats.appearancesInList1, stats.displayItem));

            if (stats.appearancesInList2 > 0 && stats.appearancesInList1 == 0)
                list2Only.push_back(formatOneCountLine(stats.appearancesInList2, stats.displayItem));

            if (stats.appearancesInList1 > 0 && stats.appearancesInList2 > 0)
                listCommon.push_back(formatTwoCountLine(stats.appearancesInList1,
                                                        stats.appearancesInList2,
                                                        stats.displayItem));
        }

        // Append the three result sections (single undo step for the whole run).
        sci(s, SCI_BEGINUNDOACTION, 0, 0);

        writeTextIntoCurrentScintilla(s, formatSectionHeaderCommon(listCommon.size()));
        writeTextArrayIntoCurrentScintilla_lineByLine(s, listCommon);

        writeTextIntoCurrentScintilla(s, formatSectionHeaderSingle("   LIST 1 ONLY", list1Only.size()));
        writeTextArrayIntoCurrentScintilla_lineByLine(s, list1Only);

        writeTextIntoCurrentScintilla(s, formatSectionHeaderSingle("   LIST 2 ONLY", list2Only.size()));
        writeTextArrayIntoCurrentScintilla_lineByLine(s, list2Only);

        sci(s, SCI_ENDUNDOACTION, 0, 0);
    }
}

// About — native NSAlert (macOS style), with a short usage sample.
void cmdAbout() {
    @autoreleasepool {
        NSAlert *a = [[NSAlert alloc] init];
        a.alertStyle = NSAlertStyleInformational;
        a.messageText = @"NppCrossCheck";
        a.informativeText =
            @"NppCrossCheck for Notepad++ (macOS port)\n"
            @"Version 1.0.0\n\n"
            @"Compares two lists in the current document and appends a report — "
            @"COMMON, LIST 1 ONLY, LIST 2 ONLY — to the end of the document. "
            @"Matching is case-insensitive; per-list counts are shown.\n\n"
            @"How to use:\n"
            @"1. Type two lists, one item per line, separated by a blank line.\n"
            @"2. Run Plugins > NppCrossCheck > CrossCheck.\n"
            @"3. The report is appended at the end of the document.\n\n"
            @"Example:\n"
            @"  list 1: apple, banana, cherry, banana\n"
            @"  list 2: banana, cherry, date\n"
            @"  -> COMMON: banana (2/1), cherry (1/1)\n"
            @"  -> LIST 1 ONLY: apple\n"
            @"  -> LIST 2 ONLY: date\n\n"
            @"Original Windows plugin by Pablo Lopez (GPL v2)\n"
            @"macOS port by Andrey Letov\n"
            @"Project home: https://github.com/nextpad-plus-plus-plugins/NppCrossCheck.macos";
        [a addButtonWithTitle:@"OK"];
        [a runModal];
    }
}

} // namespace

// ── plugin exports ────────────────────────────────────────────────────────────
extern "C" NPP_EXPORT void setInfo(NppData data) {
    nppData = data;

    memset(funcItem, 0, sizeof(funcItem));
    memset(&gShortcut, 0, sizeof(gShortcut));

    // Alt+L on Windows → Option+L on macOS (no Cmd-key collision).
    gShortcut._isCtrl  = false;
    gShortcut._isAlt   = true;   // Option
    gShortcut._isShift = false;
    gShortcut._isCmd   = false;
    gShortcut._key     = 0x4C;   // 'L'

    strncpy(funcItem[0]._itemName, "CrossCheck", NPP_MENU_ITEM_SIZE - 1);
    funcItem[0]._pFunc = compareLists;
    funcItem[0]._init2Check = false;
    funcItem[0]._pShKey = &gShortcut;

    strncpy(funcItem[1]._itemName, "---", NPP_MENU_ITEM_SIZE - 1);
    funcItem[1]._pFunc = nullptr;

    strncpy(funcItem[2]._itemName, "About...", NPP_MENU_ITEM_SIZE - 1);
    funcItem[2]._pFunc = cmdAbout;
}

extern "C" NPP_EXPORT const char *getName() { return PLUGIN_NAME; }

extern "C" NPP_EXPORT FuncItem *getFuncsArray(int *nbF) {
    *nbF = nbFunc;
    return funcItem;
}

extern "C" NPP_EXPORT void beNotified(SCNotification *notifyCode) {
    (void)notifyCode;  // menu-only plugin: no notifications acted upon
}

extern "C" NPP_EXPORT intptr_t messageProc(uint32_t Message, uintptr_t wParam, intptr_t lParam) {
    (void)Message; (void)wParam; (void)lParam;
    return 1;
}
