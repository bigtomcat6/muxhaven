import Darwin

let arguments = CommandLine.arguments
guard arguments.count == 3,
      arguments.dropFirst().allSatisfy({ path in
          path.hasPrefix("/") && !path.hasSuffix("/")
              && !path.split(separator: "/").contains(where: { $0 == "." || $0 == ".." })
      }) else {
    fputs("Usage: exact-rename <absolute source> <absolute destination>\n", stderr)
    exit(2)
}
// Public SDK sys/stdio.h flags: exact destination, no replacement or symlink traversal.
guard renamex_np(arguments[1], arguments[2], UInt32(RENAME_EXCL | RENAME_NOFOLLOW_ANY)) == 0 else {
    perror("Exclusive app rename failed")
    exit(1)
}
