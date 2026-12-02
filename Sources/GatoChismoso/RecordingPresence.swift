import Darwin
import Foundation

/// A recording owns a shared POSIX record lock. Lirón queries the kernel for a
/// conflicting writer, so simultaneous GUI/CLI captures compose and crashes clear
/// automatically. The empty file is stable; removing it would split the lock.
final class RecordingPresence {
    static let changed = Notification.Name("com.santiagodetuna.gato.recording-activity.v1")
    static let file = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/Gato Chismoso/recording-activity-v1.lock")
    private let file: URL
    private let changed: Notification.Name
    private var descriptor: Int32 = -1

    init(file: URL = RecordingPresence.file, changed: Notification.Name = RecordingPresence.changed) {
        self.file = file
        self.changed = changed
    }

    func begin() {
        guard descriptor < 0 else { return }
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(),
                                                     withIntermediateDirectories: true,
                                                     attributes: [.posixPermissions: 0o700])
        } catch {
            NSLog("Gato: no se pudo preparar el indicador de grabación: %@", error.localizedDescription)
            return
        }
        let fd = open(file.path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else {
            NSLog("Gato: error al abrir el indicador de grabación (%d)", errno)
            return
        }
        var lock = flock()
        lock.l_type = Int16(F_RDLCK)
        lock.l_whence = Int16(SEEK_SET)
        guard Darwin.fcntl(fd, F_SETLK, &lock) == 0 else {
            let code = errno
            close(fd)
            NSLog("Gato: error al anunciar la grabación (%d)", code)
            return
        }
        descriptor = fd
        announce()
    }

    func end() {
        guard descriptor >= 0 else { return }
        close(descriptor)
        descriptor = -1
        announce()
    }

    deinit { end() }

    private func announce() {
        DistributedNotificationCenter.default().postNotificationName(changed, object: nil, userInfo: nil, deliverImmediately: true)
    }
}
