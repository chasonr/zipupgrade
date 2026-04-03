// implode.d

import std.algorithm;
import std.stdio;
import std.zlib;
import filedata;
import zipfile;

struct ImplodeTree {
    // Each bit indexes this array
    // The value is 0-255 for a terminal value and 256-511 for an index
    // to another node in the tree
    // For 256-511, subtract 256 for the actual index
    // 0xFFFF marks an invalid entry
    ushort[2] next;
};

// Recompress and return the recompressed data
ubyte[]
recompressImplode(
        ref File in_zip,
        ulong compressedSize, ulong uncompressedSize,
        ushort bitFlags)
{
    auto uncompBuf = new ubyte[uncompressedSize];

    bool haveLiteralTree = (bitFlags & 0x04) != 0;
    bool window8K = (bitFlags & 0x02) != 0;

    FileData in_file;
    in_file.in_zip = in_zip;
    in_file.compressedSize = compressedSize;
    in_file.bits = 0;
    in_file.numBits = 0;

    ImplodeTree[256] literalTree;
    ImplodeTree[64] lengthTree;
    ImplodeTree[64] distanceTree;

    if (haveLiteralTree) {
        readTree(in_file, literalTree);
    }
    readTree(in_file, lengthTree);
    readTree(in_file, distanceTree);

    ulong uncCount = 0;
    while (uncCount < uncompressedSize) {
        try {
            // Read one bit: literal or copy marker?
            uint literal;
            readBits(in_file, 1, literal);

            if (literal) {
                // Literal byte found
                uint b;
                if (haveLiteralTree) {
                    b = SFDecode(in_file, literalTree);
                } else {
                    readBits(in_file, 8, b);
                }
                uncompBuf[uncCount++] = cast(ubyte)b;
            } else {
                // Copy marker found
                uint dist_low, dist_high;
                uint length1, length2;
                uint distance;
                uint length;

                // Low bits of distance
                readBits(in_file, window8K ? 7 : 6, dist_low);
                // High bits of distance
                dist_high = SFDecode(in_file, distanceTree);
                // Complete distance
                distance = (dist_high << (window8K ? 7 : 6))
                     + dist_low + 1;

                // First part of length
                length1 = SFDecode(in_file, lengthTree);
                length = length1;
                if (length1 == 63) {
                    // Second part of length
                    readBits(in_file, 8, length2);
                    length += length2;
                }
                length += haveLiteralTree ? 3 : 2;

                length = min(length, uncompressedSize - uncCount);
                foreach (i; 0 .. length) {
                    ubyte b = (distance > uncCount) ? 0 : uncompBuf[uncCount - distance];
                    uncompBuf[uncCount++] = b;
                }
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

// Read one Shannon-Fano tree from the archive
static void
readTree(ref FileData in_file, ImplodeTree[] tree)
{
    try {
        // Raw data for the tree (5.3.7):
        // Number of bytes that encode the tree
        ubyte[] ptr = readBytes(in_file, 1);
        uint tree_bytes = ptr[0] + 1;

        // The code counts and bit lengths
        auto tree_data = readBytes(in_file, tree_bytes);

        // Set the bit lengths
        uint k = 0;
        ubyte[256] bit_lengths;
        foreach (j; 0 .. tree_bytes) {
            uint count = (tree_data[j] >> 4) + 1;
            ubyte length = (tree_data[j] & 0x0F) + 1;
            while (count != 0) {
                if (k >= tree.length) {
                    throw new ZipError("imploded data is corrupt");
                }
                bit_lengths[k++] = length;
                --count;
            }
        }
        if (k != tree.length) {
            throw new ZipError("imploded data is corrupt");
        }

        // Construct the codes
        uint next_code = 0x10000;
        uint bit = 0x8000;
        ushort[256] codes;
        foreach (i; 1 .. 17) {
            foreach (j; 0 .. tree.length) {
                if (bit_lengths[j] == i) {
                    if (next_code < bit) {
                        throw new ZipError("imploded data is corrupt");
                    }
                    next_code -= bit;
                    codes[j] = cast(ushort)next_code;
                }
            }
            bit >>= 1;
        }

        // Build the tree
        foreach (ref t; tree) {
            t.next[0] = 0xFFFF;
            t.next[1] = 0xFFFF;
        }
        uint tree_size = 1;
        foreach (i; 0 .. tree.length) {
            ushort code = codes[i];
            ubyte length = bit_lengths[i];
            uint node = 0;
            for (uint j = 0; j + 1 < length; ++j) {
                bit = (code >> (15 - j)) & 1;
                if (tree[node].next[bit] == 0xFFFF) {
                    if (tree_size >= tree.length - 1) {
                        throw new ZipError("imploded data is corrupt");
                    }
                    tree[node].next[bit] = cast(ushort)(tree_size + 0x100);
                    ++tree_size;
                }
                if (tree[node].next[bit] < 0x100) {
                    throw new ZipError("imploded data is corrupt");
                }
                node = tree[node].next[bit] - 0x100;
            }
            bit = (code >> (16 - length)) & 1;
            tree[node].next[bit] = cast(ushort)i;
        }
    }
    catch (ZipEndOfData e) {
        throw new ZipError("imploded data ended unexpectedly");
    }
}

// Decode an element through a Shannon-Fano tree
static int
SFDecode(ref FileData in_file, const ImplodeTree[] tree)
{
    uint node = 0;
    int err;

    while (true) {
        uint node2;
        uint bit;

        readBits(in_file, 1, bit);
        node2 = tree[node].next[bit];
        if (node2 < 0x100) {
            return node2;
        }
        if (node2 == 0xFFFF) {
            throw new ZipError("imploded data is corrupt");
        }
        node = node2 - 0x100;
    }
}
