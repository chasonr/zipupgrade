// zipupgrade.d

import std.algorithm;
import std.format;
import std.stdio;
import core.stdc.stdlib;
import zipfile;
import implode;
import reduce;
import shrink;

int
main(string[] argv)
{
    ZipOptions options = getOptions(argv);
    auto path = argv[1];
    auto outPath = options.output == "" ? "upgraded.zip" : options.output;

    try {
        auto zip = new ZipFile;

        // Read the input Zip
        auto in_zip = File(path, "rb");
        zip.readZipFile(in_zip);
        zip.checkForOverlaps();
    
        // Copy elements to the output Zip
        auto out_zip = File(outPath, "wb");

        // Copy local file headers and compressed elements
        foreach (cdr; zip.cdrList) {
            if (cdr.local) {
                ubyte[] data;
                cdr.localHeader = out_zip.tell();
                in_zip.seek(cdr.local.recEnd);
                // TODO: encrypted elements are not yet supported
                if ((cdr.bitFlags & 0x0001) == 0) {
                    // Recompress elements using Shrink, Reduce or Implode
                    try {
                        switch (cdr.method) {
                        case 1:  // Shrink
                            data = recompressShrink(
                                    in_zip,
                                    cdr.compressedSize,
                                    cdr.uncompressedSize);
                            break;
                        case 2:  // Reduce 1
                        case 3:  // Reduce 2
                        case 4:  // Reduce 3
                        case 5:  // Reduce 4
                            data = recompressReduce(
                                    in_zip,
                                    cdr.compressedSize,
                                    cdr.uncompressedSize,
                                    cdr.method - 1);
                            break;
                        case 6:  // Implode
                            data = recompressImplode(
                                    in_zip,
                                    cdr.compressedSize,
                                    cdr.uncompressedSize,
                                    cdr.bitFlags);
                            break;

                        default:
                            break;
                        }
                    }
                    catch (ZipError err) {
                        // If decompression fails, copy the element unchanged
                        stderr.writef("%s: %s\n", cdr.name, err.msg);
                        data = null;
                    }
                }
                if (data) {
                    // Element was recompressed
                    cdr.bitFlags = (cdr.bitFlags & ~0x0006) | 0x0002; // Maximum
                    cdr.compressedSize = data.length;
                    cdr.method = 8; // Deflate
                    cdr.local.bitFlags = (cdr.local.bitFlags & ~0x0006) | 0x0002; // Maximum
                    cdr.local.compressedSize = cdr.compressedSize;
                    cdr.local.method = cdr.method;
                    ubyte ver = cdr.versionMade & 0xFF;
                    if (ver < 20) {
                        cdr.versionMade = (cdr.versionMade & 0xFF00) | ver;
                    }
                    if (cdr.versionNeeded < 20) {
                        cdr.versionNeeded = 20;
                    }
                    if (cdr.local.versionNeeded < 20) {
                        cdr.local.versionNeeded = 20;
                    }
                    if (zip.eocd.versionNeeded < 20) {
                        zip.eocd.versionNeeded = 20;
                    }
                    cdr.local.write(out_zip);
                    out_zip.rawWrite(data);
                } else {
                    // Copy the element unchanged
                    cdr.local.write(out_zip);
                    copyBytes(out_zip, in_zip, cdr.compressedSize);
                }
            }
        }

        // Copy central directory records
        zip.eocd.dirStart = out_zip.tell();
        foreach (cdr; zip.cdrList) {
            if (cdr.local) {
                cdr.write(out_zip);
            }
        }
        zip.eocd.dirSize = out_zip.tell() - zip.eocd.dirStart;

        // Copy end of central directory record
        zip.eocd.write(out_zip);

        return EXIT_SUCCESS;
    }
    catch (ZipError err) {
        error(format("%s: %s\n", path, err.msg));
        return EXIT_FAILURE;
    }
}

// Copy bytes verbatim without interpretation
static void
copyBytes(ref File out_zip, ref File in_zip, ulong size)
{
    ubyte[4096] buf;
    ulong count = 0;

    while (count < size) {
        ulong block_size = min(buf.length, size - count);
        in_zip.rawRead(buf[0 .. block_size]);
        out_zip.rawWrite(buf[0 .. block_size]);
        count += block_size;
    }
}

struct ZipOptions {
    string output;
};

static ZipOptions
getOptions(ref string[] args)
{
    import std.getopt;

    ZipOptions options;

    try {
        auto helpInfo = getopt(
            args,
            "o|output", "Set the output file name", &options.output
        );
        if (helpInfo.helpWanted) {
            writef("Usage: %s [options] <pathname>\n\n", args[0]);
            defaultGetoptPrinter("Options for this program follow.\n", helpInfo.options);
            exit(EXIT_FAILURE);
        }
    }
    catch (GetOptException exc) {
        error(exc.msg);
    }

    if (args.length != 2) {
        error("Need exactly one zip file name");
    }

    return options;
}

// Print an error message and exit
static void
error(string msg)
{
    stderr.writeln(msg);
    exit(EXIT_FAILURE);
}
