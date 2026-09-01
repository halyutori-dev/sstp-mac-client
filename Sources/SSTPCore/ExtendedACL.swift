// ExtendedACL.swift — fail-closed macOS extended ACL checks for credential files.

import Darwin

public enum ExtendedACL {
    public static func wheelGID() -> gid_t? {
        guard let group = getgrnam("wheel") else { return nil }
        return group.pointee.gr_gid
    }

    /// Remove inherited/explicit extended ACL entries from an open file.
    /// The result is verified through the same fd before returning.
    public static func clearAndVerify(fd: Int32) -> Bool {
        guard let empty = acl_init(0) else { return false }
        defer { acl_free(UnsafeMutableRawPointer(empty)) }
        guard acl_set_fd_np(fd, empty, ACL_TYPE_EXTENDED) == 0 else { return false }
        return hasNoEntries(fd: fd)
    }

    /// Return true only when the extended ACL API positively reports no ACEs.
    /// Any unsupported or ambiguous error is treated as unsafe.
    public static func hasNoEntries(fd: Int32) -> Bool {
        errno = 0
        guard let acl = acl_get_fd_np(fd, ACL_TYPE_EXTENDED) else {
            return errno == ENOENT
        }
        defer { acl_free(UnsafeMutableRawPointer(acl)) }
        var entry: acl_entry_t?
        errno = 0
        if acl_get_entry(acl, ACL_FIRST_ENTRY.rawValue, &entry) == 0 {
            return false
        }
        // An allocated-but-empty ACL is reported as EINVAL by some macOS
        // releases; acl_valid confirms that this is a valid empty ACL rather
        // than an unsupported/ambiguous API result.
        if errno == EINVAL { return acl_valid(acl) == 0 }
        return errno == 0
    }
}
