// zipfile.d

import std.algorithm;
import std.stdio;

// Throw this on any error in the Zip file
class ZipError : Error {
    this(string msg) {
        super(msg);
    }
};

// Signatures of various Zip records
enum ZipRecType {
    unknown  = 0,
    compdata = 1,
    cdr      = 0x02014B50,
    lfh      = 0x04034B50,
    eocd     = 0x06054B50,
    zip64cdr = 0x06064B50,
    zip64loc = 0x07064B50
};

// Array of Zip file elements, to detect overlaps
class ZipRecord {
public:
    ulong recStart;       // (Not in file) offset where this record begins
    ulong recEnd;         // (Not in file) offset where this record ends
    ZipRecType signature; // Signature of record
};

// End of central directory (4.3.14 and 4.3.16)
class ZipEndOfCentralDirectory : ZipRecord {
public:
    ulong  recSize;         // size of zip64 end of central directory record                                  ------- | 8 bytes
    ushort versionMade;     // version made by                                                                ------- | 2 bytes
    ushort versionNeeded;   // version needed to extract                                                      ------- | 2 bytes
    uint   diskNum;         // number of this disk                                                            2 bytes | 4 bytes
    uint   diskWithDir;     // number of the disk with the start of the central directory                     2 bytes | 4 bytes
    ulong  entriesThisDisk; // total number of entries in the central directory on this disk                  2 bytes | 8 bytes
    ulong  totalEntries;    // total number of entries in the central directory                               2 bytes | 8 bytes
    ulong  dirSize;         // size of the central directory                                                  4 bytes | 8 bytes
    ulong  dirStart;        // offset of start of central directory with respect to the starting disk number  4 bytes | 8 bytes
    string comment;         // .ZIP file comment length                                                       2 bytes | -------
    ulong  extraData;       // offset to extensible data sector                                               ------- | (not on disk)

    bool read(ref File zip, ZipRecord[] allSections)
    {
        // Get the size of the Zip file
        zip.seek(0, SEEK_END);
        auto zip_size = zip.tell();

        auto zip_try = zip.size;
        while (true) {
            auto try_size = min(zip_try, 4096);
            if (try_size == 0) {
                return false;
            }
            zip_try -= try_size;
            zip.seek(zip_try);
            // Look for the appropriate signature
            if (findSignature(zip, ZipRecType.eocd, try_size)) {
                break;
            }
        }

        // Found a signature, but perhaps it's not the only one
        while (true) {
            auto where = zip.tell();
            zip.seek(+1, SEEK_CUR);
            auto try_size = zip_size - zip.tell();
            if (!findSignature(zip, ZipRecType.eocd, try_size)) {
                zip.seek(where);
                break;
            }
        }

        auto eocd_pos = zip.tell();

        ubyte[22] rec1;
        zip.rawRead(rec1);
        if (zip.eof) {
            return false;
        }

        this.recStart = eocd_pos;
        this.signature = ZipRecType.eocd;

        this.recSize          = 0; // ZIP64 only
        this.versionMade      = 0; // ZIP64 only
        this.versionNeeded    = 0; // ZIP64 only
        this.diskNum          = readLE!ushort(rec1[ 4 ..  6]);
        this.diskWithDir      = readLE!ushort(rec1[ 6 ..  8]);
        this.entriesThisDisk  = readLE!ushort(rec1[ 8 .. 10]);
        this.totalEntries     = readLE!ushort(rec1[10 .. 12]);
        this.dirSize          = readLE!ulong (rec1[12 .. 16]);
        this.dirStart         = readLE!ulong (rec1[16 .. 20]);
        auto comment_len      = readLE!ushort(rec1[20 .. 22]);
        auto comment          = new char[comment_len];
        zip.rawRead(comment);
        if (zip.eof) {
            return false;
        }
        this.comment          = comment.idup;
        this.extraData        = 0; // ZIP64 only

        this.recEnd = zip.tell();
        addSection(allSections, this);

        // Look for a ZIP64 record
        if (this.recStart >= 20) {
            ubyte[20] rec2;
            auto zr2 = new ZipRecord;
            zip.seek(this.recStart - 20);
            zr2.recStart = zip.tell();
            zip.rawRead(rec2);
            zr2.recEnd = zip.tell();
            zr2.signature = ZipRecType.zip64loc;
            if (!zip.eof && readLE!uint(rec2[0 .. 4]) == ZipRecType.zip64loc) {
                // 4.3.15
                addSection(allSections, zr2);
                auto zr3 = new ZipRecord;
                auto eocd64 = readLE!uint(rec2[4 .. 8]);
                auto eocd64_offset = readLE!ulong(rec2[8 .. 16]);
                auto num_disks = readLE!uint(rec2[16 .. 20]);

                ubyte[56] rec3;
                zip.seek(eocd64_offset);
                zr3.recStart = zip.tell();
                zip.rawRead(rec3);
                zr3.signature = ZipRecType.zip64cdr;
                if (readLE!uint(rec3[0 .. 4]) == ZipRecType.zip64cdr) {
                    this.recSize         = readLE!ulong (rec3[ 4 .. 12]);
                    this.versionMade     = readLE!ushort(rec3[12 .. 14]);
                    this.versionNeeded   = readLE!ushort(rec3[14 .. 16]);
                    this.diskNum         = readLE!uint  (rec3[16 .. 20]);
                    this.diskWithDir     = readLE!uint  (rec3[20 .. 24]);
                    this.entriesThisDisk = readLE!ulong (rec3[24 .. 32]);
                    this.totalEntries    = readLE!ulong (rec3[32 .. 40]);
                    this.dirSize         = readLE!ulong (rec3[40 .. 48]);
                    this.dirStart        = readLE!ulong (rec3[48 .. 56]);
                    this.extraData       = zip.tell();
                    zr3.recEnd = zr3.recStart + this.recSize;
                    addSection(allSections, zr3);
                }
            }
        }

        return true;
    }

    void write(ref File zip)
    {
        // Do we need the Zip64 records?
        bool zip64 = versionMade != 0
                  || versionNeeded != 0
                  || diskNum >= 0xFFFF
                  || diskWithDir >= 0xFFFF
                  || entriesThisDisk >= 0xFFFF
                  || totalEntries >= 0xFFFF
                  || dirSize >= 0xFFFFFFFF
                  || dirStart >= 0xFFFFFFFF;

        if (zip64) {
            // Locator record will need this
            ulong where = zip.tell();

            // Zip64 version of end of central directory
            ubyte[56] eocd64;
            writeLE(eocd64[ 0 ..  4], ZipRecType.zip64cdr);
            writeLE(eocd64[ 4 .. 12], eocd64.length - 12);
            writeLE(eocd64[12 .. 14], versionMade);
            writeLE(eocd64[14 .. 16], versionNeeded);
            writeLE(eocd64[16 .. 20], diskNum);
            writeLE(eocd64[20 .. 24], diskWithDir);
            writeLE(eocd64[24 .. 32], entriesThisDisk);
            writeLE(eocd64[32 .. 40], totalEntries);
            writeLE(eocd64[40 .. 48], dirSize);
            writeLE(eocd64[48 .. 56], dirStart);
            // FIXME: original EOCD64 may be longer; pass further bytes unchanged
            zip.rawWrite(eocd64);

            // Locator record
            ubyte[20] locator;
            writeLE(locator[ 0 ..  4], ZipRecType.zip64loc);
            writeLE(locator[ 4 ..  8], diskNum);
            writeLE(locator[ 8 .. 16], where);
            writeLE(locator[16 .. 20], 1); // FIXME: this is the total number of disks
            zip.rawWrite(locator);
        }

        ubyte[22] eocd_raw;
        writeLE(eocd_raw[ 0 ..  4], ZipRecType.eocd);
        writeLE(eocd_raw[ 4 ..  6], diskNum);
        writeLE(eocd_raw[ 6 ..  8], diskWithDir);
        writeLE(eocd_raw[ 8 .. 10], entriesThisDisk);
        writeLE(eocd_raw[10 .. 12], totalEntries);
        writeLE(eocd_raw[12 .. 16], dirSize);
        writeLE(eocd_raw[16 .. 20], dirStart);
        writeLE(eocd_raw[20 .. 22], comment.length);
        zip.rawWrite(eocd_raw);
        zip.rawWrite(comment);
    }
};

// Extra fields in local and central file headers
class ExtraField {
    ushort tag;
    ubyte[] data;
};

// Elements common to central and local file records
class ZipFileRecord : ZipRecord {
    ushort versionNeeded;    // version needed to extract       2 bytes
    ushort bitFlags;         // general purpose bit flag        2 bytes
    ushort method;           // compression method              2 bytes
    ushort modTime;          // last mod file time              2 bytes
    ushort modDate;          // last mod file date              2 bytes
    uint   crc32;            // crc-32                          4 bytes
    ulong  compressedSize;   // compressed size                 4 bytes
    ulong  uncompressedSize; // uncompressed size               4 bytes
    string name;             // file name length                2 bytes
    ExtraField[] extra;      // extra field length              2 bytes

    void setExtraField(const ubyte[] bytes)
    {
        ulong count = 0;

        if (extra is null) {
            extra = new ExtraField[0];
        }
        extra.length = 0;
        while (count + 4 <= bytes.length) {
            auto e = new ExtraField;
            e.tag = readLE!ushort(bytes[0 .. 2]);
            auto length = readLE!ushort(bytes[2 .. 4]);
            count += 4;
            if (length <= bytes.length - count) {
                e.data = bytes[count .. count+length].dup;
            } else {
                e.data = bytes[count .. $].dup;
                e.data.length = length;
            }
            ++extra.length;
            extra[$ - 1] = e;
            count += length;

            // Look for record with Zip64 data
            if (e.tag == 1) {
                if (e.data.length >= 8) {
                    uncompressedSize = readLE!ulong(e.data[0 .. 8]);
                }
                if (e.data.length >= 16) {
                    compressedSize = readLE!ulong(e.data[8 .. 16]);
                }
            }
        }
    }

    // Repack the extra field as bytes, replacing type 0x0001 with extra1
    ubyte[] packExtraField(const ubyte[] extra1)
    {
        // Determine the size of the extra field
        ulong extra_size = (extra1 is null) ? 0 : (extra1.length + 4);
        foreach (e; extra) {
            if (e.tag != 0x0001) {
                extra_size += e.data.length + 4;
            }
        }

        auto extra_raw = new ubyte[extra_size];
        ulong count = 0;

        // Place record 1 if provided
        if (!(extra1 is null)) {
            writeLE(extra_raw[ 0 .. 2], 0x0001);
            writeLE(extra_raw[ 2 .. 4], extra1.length);
            extra_raw[4 .. 4+extra1.length] = extra1;
            count += extra1.length + 4;
        }

        // Place other records
        foreach (e; extra) {
            if (e.tag != 0x0001) {
                writeLE(extra_raw[count+0 .. count+2], e.tag);
                writeLE(extra_raw[count+2 .. count+4], e.data.length);
                count += 4;
                extra_raw[count .. count+e.data.length] = e.data;
                count += e.data.length;
            }
        }

        return extra_raw;
    }
};

// Central directory record (4.3.12)
class ZipCentralDirectoryRecord : ZipFileRecord {
public:
    ushort versionMade;      // version made by                 2 bytes
    string comment;          // file comment length             2 bytes
    uint   diskNumber;       // disk number start               2 bytes
    ushort internalAttr;     // internal file attributes        2 bytes
    uint   externalAttr;     // external file attributes        4 bytes
    ulong  localHeader;      // relative offset of local header 4 bytes
                             // file name (variable size)
                             // extra field (variable size)
                             // file comment (variable size)
    ZipLocalFileHeader local;

    bool read(ref File zip, ZipRecord[] allSections)
    {
        this.recStart = zip.tell();
        this.signature = ZipRecType.cdr;

        // Read the fixed fields
        ubyte[46] rec1;
        zip.rawRead(rec1);
        if (zip.eof || readLE!uint(rec1[0 .. 4]) != ZipRecType.cdr) {
            return false;
        }
        
        this.versionMade      = readLE!ushort(rec1[ 4 ..  6]);
        this.versionNeeded    = readLE!ushort(rec1[ 6 ..  8]);
        this.bitFlags         = readLE!ushort(rec1[ 8 .. 10]);
        this.method           = readLE!ushort(rec1[10 .. 12]);
        this.modTime          = readLE!ushort(rec1[12 .. 14]);
        this.modDate          = readLE!ushort(rec1[14 .. 16]);
        this.crc32            = readLE!uint  (rec1[16 .. 20]);
        this.compressedSize   = readLE!uint  (rec1[20 .. 24]);
        this.uncompressedSize = readLE!uint  (rec1[24 .. 28]);
        auto nameLength       = readLE!ushort(rec1[28 .. 30]);
        auto extraLength      = readLE!ushort(rec1[30 .. 32]);
        auto commentLength    = readLE!ushort(rec1[32 .. 34]);
        this.diskNumber       = readLE!ushort(rec1[34 .. 36]);
        this.internalAttr     = readLE!ushort(rec1[36 .. 38]);
        this.externalAttr     = readLE!uint  (rec1[38 .. 42]);
        this.localHeader      = readLE!uint  (rec1[42 .. 46]);

        // Read the name
        auto name = new char[nameLength];
        zip.rawRead(name);
        this.name = name.idup;

        // Read the extra field
        auto extra = new ubyte[extraLength];
        zip.rawRead(extra);
        setExtraField(extra);

        // Read the comment
        auto comment = new char[commentLength];
        zip.rawRead(comment);
        this.comment = comment.idup;

        if (zip.eof) {
            return false;
        }

        this.recEnd = zip.tell();
        this.local = null; // read this later
        addSection(allSections, this);
        return true;
    }

    void write(ref File zip)
    {
        // Do we need the Zip64 record?
        bool zip64 = uncompressedSize >= 0xFFFFFFFF
                  || compressedSize >= 0xFFFFFFFF
                  || localHeader >= 0xFFFFFFFF
                  || diskNumber >= 0xFFFF;
        ubyte[] extra1 = null;
        if (zip64) {
            extra1 = new ubyte[28];
            writeLE(extra1[ 0 ..  8], uncompressedSize);
            writeLE(extra1[ 8 .. 16], compressedSize);
            writeLE(extra1[16 .. 24], localHeader);
            writeLE(extra1[24 .. 28], diskNumber);
        }
        auto extra_raw = packExtraField(extra1);

        ubyte[46] cdr_raw;

        writeLE(cdr_raw[ 0 ..  4], ZipRecType.cdr);
        writeLE(cdr_raw[ 4 ..  6], versionMade);
        writeLE(cdr_raw[ 6 ..  8], versionNeeded);
        writeLE(cdr_raw[ 8 .. 10], bitFlags);
        writeLE(cdr_raw[10 .. 12], method);
        writeLE(cdr_raw[12 .. 14], modTime);
        writeLE(cdr_raw[14 .. 16], modDate);
        writeLE(cdr_raw[16 .. 20], crc32);
        writeLE(cdr_raw[20 .. 24], min(compressedSize, 0xFFFFFFFF));
        writeLE(cdr_raw[24 .. 28], min(uncompressedSize, 0xFFFFFFFF));
        writeLE(cdr_raw[28 .. 30], name.length);
        writeLE(cdr_raw[30 .. 32], extra_raw.length);
        writeLE(cdr_raw[32 .. 34], comment.length);
        writeLE(cdr_raw[34 .. 36], min(diskNumber, 0xFFFF));
        writeLE(cdr_raw[36 .. 38], internalAttr);
        writeLE(cdr_raw[38 .. 42], externalAttr);
        writeLE(cdr_raw[42 .. 46], min(localHeader, 0xFFFFFFFF));

        zip.rawWrite(cdr_raw);
        zip.rawWrite(name);
        zip.rawWrite(extra_raw);
        zip.rawWrite(comment);
    }

    override void setExtraField(const ubyte[] bytes)
    {
        super.setExtraField(bytes);
        foreach (e; extra) {
            if (e.tag == 1) {
                if (e.data.length >= 24) {
                    localHeader = readLE!ulong(e.data[16 .. 24]);
                }
                if (e.data.length >= 28) {
                    diskNumber = readLE!uint(e.data[24 .. 28]);
                }
            }
        }
    }
};

// Local file header (4.3.7)
class ZipLocalFileHeader : ZipFileRecord {
public:
    bool read(ref File zip, ZipRecord[] allSections)
    {
        this.recStart = zip.tell();
        this.signature = ZipRecType.lfh;

        ubyte[30] rec;
        zip.rawRead(rec);
        if (zip.eof || readLE!uint(rec[0 .. 4]) != ZipRecType.lfh) {
            return false;
        }

        // Read the fixed fields
        this.versionNeeded    = readLE!ushort(rec[ 4 ..  6]);
        this.bitFlags         = readLE!ushort(rec[ 6 ..  8]);
        this.method           = readLE!ushort(rec[ 8 .. 10]);
        this.modTime          = readLE!ushort(rec[10 .. 12]);
        this.modDate          = readLE!ushort(rec[12 .. 14]);
        this.crc32            = readLE!uint  (rec[14 .. 18]);
        this.compressedSize   = readLE!uint  (rec[18 .. 22]);
        this.uncompressedSize = readLE!uint  (rec[22 .. 26]);
        auto nameLength       = readLE!ushort(rec[26 .. 28]);
        auto extraLength      = readLE!ushort(rec[28 .. 30]);

        // Read the name
        auto name = new char[nameLength];
        zip.rawRead(name);
        this.name = name.idup;

        // Read the extra field
        auto extra = new ubyte[extraLength];
        zip.rawRead(extra);
        setExtraField(extra);

        if (zip.eof) {
            return false;
        }

        this.recEnd = zip.tell();
        addSection(allSections, this);
        return true;
    }

    void write(ref File zip)
    {
        // Do we need the Zip64 record?
        bool zip64 = uncompressedSize >= 0xFFFFFFFF
                  || compressedSize >= 0xFFFFFFFF;
        ubyte[] extra1 = null;
        if (zip64) {
            extra1 = new ubyte[16];
            writeLE(extra1[ 0 ..  8], uncompressedSize);
            writeLE(extra1[ 8 .. 16], compressedSize);
        }
        auto extra_raw = packExtraField(extra1);

        ubyte[30] cdr_raw;

        writeLE(cdr_raw[ 0 ..  4], ZipRecType.lfh);
        writeLE(cdr_raw[ 4 ..  6], versionNeeded);
        writeLE(cdr_raw[ 6 ..  8], bitFlags);
        writeLE(cdr_raw[ 8 .. 10], method);
        writeLE(cdr_raw[10 .. 12], modTime);
        writeLE(cdr_raw[12 .. 14], modDate);
        writeLE(cdr_raw[14 .. 18], crc32);
        writeLE(cdr_raw[18 .. 22], min(compressedSize, 0xFFFFFFFF));
        writeLE(cdr_raw[22 .. 26], min(uncompressedSize, 0xFFFFFFFF));
        writeLE(cdr_raw[26 .. 28], name.length);
        writeLE(cdr_raw[28 .. 30], extra_raw.length);

        zip.rawWrite(cdr_raw);
        zip.rawWrite(name);
        zip.rawWrite(extra_raw);
    }
};

class ZipFile {
public:
    // Read the central directory and local headers
    void
    readZipFile(ref File zip)
    {
        // Find where the Zip data starts
        skipDosExecutable(zip);
        ulong zipStart = 0;
        if (findSignature(zip, ZipRecType.lfh, ulong.max)) {
            zipStart = zip.tell();
        } else {
            // No local file header found; zip is empty, or file is not a zip
            throw new ZipError("No local file header found");
        }

        // Find the end of central directory record
        eocd = new ZipEndOfCentralDirectory;
        if (!eocd.read(zip, allSections)) {
            throw new ZipError("End of central directory not found");
        }

        // Read the central directory
        // First, assume that the offsets in the records are true
        cdrList = readFileDirectory(zip, eocd, 0);
        if (cdrList.length < eocd.totalEntries && zipStart != 0) {
            // Try again, assuming that offsets are from the first local header
            cdrList = readFileDirectory(zip, eocd, zipStart);
        }

        if (cdrList.length == 0) {
            // Zip is empty or ill-formed
            throw new ZipError("No files found in the Zip file");
        }
    }

    // Check for overlapping elements; this can be a sign of a malicious Zip
    void
    checkForOverlaps()
    {
        sortSections();
        foreach (i; 1 .. allSections.length) {
            if (allSections[i-1].recEnd > allSections[i].recStart) {
                throw new ZipError("Zip contains overlapping elements");
            }
        }
    }

    // These contain the directory of files in the Zip
    ZipEndOfCentralDirectory eocd;
    ZipCentralDirectoryRecord[] cdrList;

private:
    ZipRecord[] allSections;

    // Sort sections
    void
    sortSections()
    {
        allSections.sort!("a.recStart < b.recStart || (a.recStart == b.recStart && a.recEnd < b.recEnd)");
    }

    bool
    findZipStart(ref File zip)
    {
        skipDosExecutable(zip);
        return findSignature(zip, ZipRecType.lfh, ulong.max);
    }

    // Return true if the local header is consistent with the central directory
    // record
    bool
    isLocalHeaderConsistent(const ZipCentralDirectoryRecord cdr)
    {
        auto lfh = cdr.local;
        if (lfh is null) {
            return false;
        }
        // Check sizes and CRC only if the data descriptor (4.3.9) is not used
        if ((lfh.bitFlags & 0x08) == 0) {
            if (lfh.crc32 != cdr.crc32
            ||  lfh.compressedSize != cdr.compressedSize
            ||  lfh.uncompressedSize != cdr.uncompressedSize) {
                return false;
            }
        }
        return lfh.method == cdr.method
            && lfh.modTime == cdr.modTime
            && lfh.modDate == cdr.modDate
            && lfh.name == cdr.name;
    }

    ZipCentralDirectoryRecord[]
    readFileDirectory(ref File zip, ZipEndOfCentralDirectory eocd, ulong offset)
    {
        zip.seek(eocd.dirStart + offset);
        auto dirEnd = eocd.dirStart + eocd.dirSize;
        auto cdrList = new ZipCentralDirectoryRecord[eocd.totalEntries];
        foreach (i; 0 .. eocd.totalEntries) {
            cdrList[i] = new ZipCentralDirectoryRecord;
            if (!cdrList[i].read(zip, allSections) || zip.tell() > dirEnd + offset) {
                cdrList.length = i;
                break;
            }
        }
        foreach (cdr; cdrList) {
            zip.seek(cdr.localHeader + offset);
            cdr.local = new ZipLocalFileHeader;
            if (!cdr.local.read(zip, allSections)) {
                cdr.local = null;
            }

            // Include the compressed data in allSections
            auto compData = new ZipRecord;
            compData.recStart = zip.tell();
            compData.recEnd = compData.recStart + cdr.compressedSize;
            compData.signature = ZipRecType.compdata;
            addSection(allSections, compData);
        }

        return cdrList;
    }
};

// Add a new section
private void
addSection(ZipRecord[] allSections, ZipRecord rec)
{
    ++allSections.length;
    allSections[$-1] = rec;
}

// If the file begins with a DOS executable, skip the executable part
private bool
skipDosExecutable(ref File zip)
{
    // TODO: Recognize NE, LX, PE types and seek past them

    auto where = zip.tell();
    bool has_exe = false;

    do {
        // Read the header
        ubyte[28] header;
        zip.rawRead(header);
        if (zip.eof) {
            break;
        }

        // Check for executable signature
        auto signature = readLE!ushort(header[0 .. 2]);
        if (signature != 0x5A4D) {
            break;
        }

        // Determine the size of the executable
        auto extra_bytes = readLE!ushort(header[2 .. 4]);
        auto num_pages = readLE!ushort(header[4 .. 6]);
        uint exe_size = num_pages*512;
        if (extra_bytes != 0) {
            exe_size = exe_size - 512 + extra_bytes;
        }

        zip.seek(where + exe_size);
        has_exe = true;
    } while (false);

    if (!has_exe) {
        zip.seek(where);
    }
    return has_exe;
}

private bool
findSignature(ref File zip, uint signature, ulong count)
{
    auto where = zip.tell();
    ubyte[4] init;
    zip.rawRead(init);
    if (zip.eof) {
        return false;
    }
    // Don't count these four bytes against the count parameter, so a signature
    // that crosses a boundary amongst multiple tries will be found

    auto word = readLE!uint(init);
    while (word != signature && count != 0) {
        ubyte[1] b;
        zip.rawRead(b);
        if (zip.eof) {
            return false;
        }
        --count;
        word = (word >> 8) | (b[0] << 24);
    }

    if (word == signature) {
        zip.seek(-4, SEEK_CUR);
        return true;
    } else {
        zip.seek(where);
        return false;
    }
}

private UType
readLE(UType)(const ubyte[] bytes)
{
    UType num = 0;
    foreach (i; 0 .. bytes.length) {
        num |= cast(UType)bytes[i] << (i*8);
    }
    return num;
}

private void
writeLE(UType)(ubyte[] bytes, UType num)
{
    foreach (i; 0 .. bytes.length) {
        bytes[i] = cast(ubyte)(num >> (8*i));
    }
}
