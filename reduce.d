// reduce.d

import std.algorithm;
import std.stdio;
import std.zlib;
import filedata;

// Decompressor state
struct FollowerSet {
    ubyte size;
    ubyte bits;
    ubyte[63] chr;
};

struct ReduceDesc {
    FollowerSet[256] folset;
    ubyte lastCh;
}

// Recompress and return the recompressed data
ubyte[]
recompressReduce(
        ref File in_zip,
        ulong compressedSize, ulong uncompressedSize,
        uint level)
{
    auto uncompBuf = new ubyte[uncompressedSize];

    FileData in_file;
    in_file.in_zip = in_zip;
    in_file.compressedSize = compressedSize;
    in_file.bits = 0;
    in_file.numBits = 0;

    // Read the follower sets
    ReduceDesc desc;
    desc.lastCh = 0;
    foreach_reverse (j; 0 .. 256) {
        readFollowerSet(in_file, desc.folset[j]);
    }

    auto lengthMask = 255 >> level;

    ulong uncCount = 0;
    while (uncCount < uncompressedSize) {
        try {
            auto b = reduceReadByte(in_file, desc);

            if (b != 0x90) {
                // Literal byte
                uncompBuf[uncCount++] = cast(ubyte)b;
            } else {
                // May be a copy marker or a literal 0x90
                b = reduceReadByte(in_file, desc);
                if (b == 0x00) {
                    // Literal 0x90
                    uncompBuf[uncCount++] = 0x90;
                } else {
                    // Copy marker
                    uint distance = b >> (8 - level);
                    uint length = b & lengthMask;
                    if (length == lengthMask) {
                        // Need another length byte
                        b = reduceReadByte(in_file, desc);
                        length += b;
                    }
                    length += 3;
                    b = reduceReadByte(in_file, desc);
                    distance = (distance << 8) + b + 1;

                    length = min(length, uncompressedSize - uncCount);
                    foreach (i; 0 .. length) {
                        ubyte b2 = (distance > uncCount) ? 0 : uncompBuf[uncCount - distance];
                        uncompBuf[uncCount++] = b2;
                    }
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

static void
readFollowerSet(ref FileData in_file, out FollowerSet folset)
{
    // Size of follower set
    uint size;
    readBits(in_file, 6, size);
    folset.size = cast(ubyte)size;

    // Size in terms of bits (e.g. 64 -> 6 bits)
    uint bits;
    for (bits = 1; (1U << bits) < size; ++bits) {}
    folset.bits = cast(ubyte)bits;

    // Read the set of bytes
    foreach (i; 0 .. size) {
        uint b;
        readBits(in_file, 8, b);
        folset.chr[i] = cast(ubyte)b;
    }
}

// Read one byte from the follower set encoding
static uint
reduceReadByte(ref FileData in_file, ref ReduceDesc desc)
{
    uint literal;

    if (desc.folset[desc.lastCh].size == 0) {
        // Always literal if the follower set is empty
        literal = 1;
    } else {
        // If the follower set is empty, the next bit determines
        // whether a literal follows
        readBits(in_file, 1, literal);
    }

    uint b;
    if (literal) {
        readBits(in_file, 8, b);
    } else {
        uint index;
        readBits(in_file, desc.folset[desc.lastCh].bits, index);
        b = desc.folset[desc.lastCh].chr[index];
    }
    desc.lastCh = cast(ubyte)b;
    return b;
}
