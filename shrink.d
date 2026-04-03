// shrink.d

import std.algorithm;
import std.stdio;
import std.zlib;
import filedata;
import zipfile;

// The dictionary is built as codes are received. "endByte" is the last
// character of the string and "next" is the code for the rest of the string.
// The string is built by chasing the "next" field until a literal (less than
// 257) is found, and then outputting the "endByte" fields in the reverse of the
// order in which they were found. "flag" indicates used and free nodes, and
// while clearing, also indicates nodes that will not be cleared.
//
// The index of a used node is the code that it stands for, minus 257.
// Codes 0 through 255 are literal bytes, and 256 is an escape code used to
// change the code size or partially clear the dictionary.
//
// The dictionary is an array of size 8192-257. The largest code size is 13,
// and so there can never be more than 8192-257 nodes in the dictionary.
//
// Unused nodes are kept in a free list, where "next" is the index of the next
// free node (not offset by 257 in this case). The free list is built at
// initialization and again when the clear code is received.
struct ShrinkDictionaryNode {
    ushort next;
    ubyte endByte;
    ubyte flag;
};

struct ShrinkDictionary {
    ShrinkDictionaryNode[8192-257] dict;
    uint freeList;

    uint codeSize;
    uint oldCode;
    ubyte lastByte;
};

// Values for ShrinkDictionary.flag
enum {
    node_free,      // Node is free
    node_used,      // Node is in use
    node_parent     // Temporary while clearing: a used node that will not be cleared
};

// Recompress and return the recompressed data
ubyte[]
recompressShrink(
        ref File in_zip,
        ulong compressedSize, ulong uncompressedSize)
{
    auto uncompBuf = new ubyte[uncompressedSize];

    FileData in_file;
    in_file.in_zip = in_zip;
    in_file.compressedSize = compressedSize;
    in_file.bits = 0;
    in_file.numBits = 0;

    ShrinkDictionary dictionary;
    initDictionary(dictionary);

    ulong uncCount = 0;
    while (uncCount < uncompressedSize) {
        try {
            // Read and decode
            if (dictionary.oldCode == 0xFFFF) {
                // First time through
                dictionary.oldCode = readCodeWithEscapes(in_file, dictionary);

                if (dictionary.oldCode >= 256) {
                    throw new ZipError("shrunk data is corrupt");
                }

                uncompBuf[uncCount++] = cast(ubyte)dictionary.oldCode;
                dictionary.lastByte = cast(ubyte)dictionary.oldCode;
            } else {
                auto newCode = readCodeWithEscapes(in_file, dictionary);
                auto outstr = lookup(dictionary, newCode);
                auto len = min(outstr.length, uncompressedSize - uncCount);
                uncompBuf[uncCount .. uncCount+len] = outstr[0 .. len];
                uncCount += len;
                addString(dictionary, dictionary.oldCode, outstr[0]);
                dictionary.oldCode = newCode;
            }
        }
        catch (ZipEndOfData eod) {
            // Not an error; we just stop decompressing
            break;
        }
    }

    // Compress using zlib
    auto deflateBuf = compress(uncompBuf[0 .. uncCount]);
    // Zip requires a bit of trimming
    deflateBuf = deflateBuf[2 .. $-4];
    return deflateBuf;
}

// Initialize the LZW dictionary
static void
initDictionary(out ShrinkDictionary dictionary)
{
    // All nodes are initially on the free list
    dictionary.freeList = 0;
    foreach (i; 0 .. dictionary.dict.length-1) {
        dictionary.dict[i].next = cast(ushort)(i + 1);
        dictionary.dict[i].flag = node_free;
    }
    dictionary.dict[$-1].next = 0xFFFF;

    dictionary.codeSize = 9;
    dictionary.lastByte = 0;
    dictionary.oldCode = 0xFFFF;
}

static ubyte[]
lookup(ref ShrinkDictionary dict, uint code)
{
//  unsigned length;
//  int index;
    uint endByte = 0xFFFFFFFF;

    // If code equals the next node, issue lastByte at the end
    if (code >= 257 && dict.dict[code - 257].flag == node_free) {
        if (code - 257 != dict.freeList) {
            throw new ZipError("shrunk data is corrupt");
        }
        endByte = dict.lastByte;
        code = dict.oldCode;
    }

    // Determine the length of the output string
    uint length = 1;
    uint index = code;
    while (index >= 257) {
        if (dict.dict[index - 257].flag == node_free) {
            endByte = dict.lastByte;
            index = dict.oldCode;
        } else {
            index = dict.dict[index - 257].next;
            ++length;
        }
    }

    // Write the string in the opposite order from how the nodes are linked
    auto str = new ubyte[length];
    uint i = length;
    index = code;
    while (index >= 257) {
        if (dict.dict[index - 257].flag == node_free) {
            endByte = dict.lastByte;
            index = dict.oldCode;
        } else {
            str[--i] = dict.dict[index - 257].endByte;
            index = dict.dict[index - 257].next;
        }
    }
    str[0] = cast(ubyte)index;

    // Update lastByte for code equal to the next node
    if (endByte <= 0xFF) {
        ++str.length;
        str[$-1] = cast(ubyte)endByte;
    }
    dict.lastByte = str[0];

    return str;
}

void
addString(ref ShrinkDictionary dict, uint code, ubyte b)
{
    uint empty;

    // Use the first empty node
    empty = dict.freeList;
    if (empty == 0xFFFF) {
        // Dictionary is full
        return;
    }
    dict.freeList = dict.dict[empty].next;

    // Add the new entry
    dict.dict[empty].next = cast(ushort)code;
    dict.dict[empty].endByte = b;
    dict.dict[empty].flag = node_used;
}

// Read a code from the file, and process any 256 escapes
static uint
readCodeWithEscapes(ref FileData in_file, ref ShrinkDictionary dict)
{
    while (true) {
        uint code;
        readBits(in_file, dict.codeSize, code);
        if (code != 256) {
            // Not an escape code
            return code;
        }

        uint code2;
        readBits(in_file, dict.codeSize, code2);

        switch (code2) {
        case 1: // Change the code size
            if (dict.codeSize >= 13) {
                throw new ZipError("shrunk data is corrupt");
            }
            ++dict.codeSize;
            break;

        case 2: // Partial clearing
            foreach (ref node; dict.dict) {
                if (node.flag != node_free) {
                    uint j = node.next;
                    if (j >= 257) {
                        dict.dict[j - 257].flag = node_parent;
                    }
                }
            }
            dict.freeList = 0xFFFF;
            foreach_reverse (i; 0 .. dict.dict.length) {
                if (dict.dict[i].flag == node_used) {
                    dict.dict[i].flag = node_free;
                } else if (dict.dict[i].flag == node_parent) {
                    dict.dict[i].flag = node_used;
                }
                if (dict.dict[i].flag == node_free) {
                    dict.dict[i].next = cast(ushort)dict.freeList;
                    dict.freeList = cast(uint)i;
                }
            }
            break;

        default: // Invalid code
            throw new ZipError("shrunk data is corrupt");
        }
    }
}
