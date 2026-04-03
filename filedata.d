// filedata.d

import std.stdio;

// Throw this when we run out of compressed bytes
class ZipEndOfData : Exception {
    this(string msg) {
        super(msg);
    }
};

struct FileData {
    File in_zip;
    ulong compressedSize;
    uint bits;
    uint numBits;
};

// Read one or more bits from the archive
void
readBits(ref FileData in_file, uint numBits, out uint bits)
{
    if (in_file.numBits < numBits) {
        uint numBytes = (numBits - in_file.numBits + 7) / 8;

        auto ptr = readBytes(in_file, numBytes);
        foreach (i; 0 .. numBytes) {
            in_file.bits |= ptr[i] << in_file.numBits;
            in_file.numBits += 8;
        }
    }

    bits = in_file.bits;
    in_file.bits >>= numBits;
    in_file.numBits -= numBits;
    bits &= (1 << numBits) - 1;
}

// Read one or more bytes from the archive
ubyte[]
readBytes(ref FileData in_file, uint numBytes)
{
    if (in_file.compressedSize < numBytes) {
        throw new ZipEndOfData("");
    }

    auto ptr = new ubyte[numBytes];
    in_file.in_zip.rawRead(ptr);
    in_file.compressedSize -= numBytes;
    return ptr;
}
