import Foundation

/// Centraliza los permisos de los artefactos sensibles que crea Gato Chismoso.
public enum FileProtection {
    public static let directoryPermissions = 0o700
    public static let filePermissions = 0o600

    /// Crea el directorio si hace falta y corrige tambien los permisos de uno existente.
    public static func ensurePrivateDirectory(at url: URL) throws {
        let fileManager = FileManager.default
        var isDirectory: ObjCBool = false

        if fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory) {
            guard isDirectory.boolValue else {
                throw CocoaError(
                    .fileWriteFileExists,
                    userInfo: [NSFilePathErrorKey: url.path]
                )
            }
        } else {
            try fileManager.createDirectory(
                at: url,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: NSNumber(value: directoryPermissions)]
            )
        }

        try fileManager.setAttributes(
            [.posixPermissions: NSNumber(value: directoryPermissions)],
            ofItemAtPath: url.path
        )
    }

    /// Corrige un archivo existente a lectura/escritura exclusiva del usuario.
    public static func protectFile(at url: URL) throws {
        let fileManager = FileManager.default
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory),
              !isDirectory.boolValue else {
            throw CocoaError(
                .fileNoSuchFile,
                userInfo: [NSFilePathErrorKey: url.path]
            )
        }

        try fileManager.setAttributes(
            [.posixPermissions: NSNumber(value: filePermissions)],
            ofItemAtPath: url.path
        )
    }

    /// Migra una carpeta configurada y los artefactos reconocibles de versiones
    /// anteriores sin cambiar archivos ajenos que compartan esa ubicacion.
    public static func secureOutputDirectory(at directory: URL) throws {
        try ensurePrivateDirectory(at: directory)
        let files = try FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        )
        for file in files where file.lastPathComponent.hasPrefix("gato-chismoso-") {
            let values = try? file.resourceValues(forKeys: [.isRegularFileKey])
            if values?.isRegularFile == true {
                try protectFile(at: file)
            }
        }
    }

    /// Escritura atomica con un temporal 0600 dentro del mismo directorio privado.
    public static func write(_ data: Data, to url: URL) throws {
        let fileManager = FileManager.default
        let directory = url.deletingLastPathComponent()
        try ensurePrivateDirectory(at: directory)

        let temporaryURL = directory.appendingPathComponent(".gato-write-\(UUID().uuidString).tmp")
        guard fileManager.createFile(
            atPath: temporaryURL.path,
            contents: nil,
            attributes: [.posixPermissions: NSNumber(value: filePermissions)]
        ) else {
            throw CocoaError(
                .fileWriteUnknown,
                userInfo: [NSFilePathErrorKey: temporaryURL.path]
            )
        }

        do {
            try protectFile(at: temporaryURL)
            let handle = try FileHandle(forWritingTo: temporaryURL)
            do {
                try handle.write(contentsOf: data)
                try handle.synchronize()
                try handle.close()
            } catch {
                try? handle.close()
                throw error
            }

            if fileManager.fileExists(atPath: url.path) {
                _ = try fileManager.replaceItemAt(
                    url,
                    withItemAt: temporaryURL,
                    backupItemName: nil,
                    options: [.usingNewMetadataOnly]
                )
            } else {
                try fileManager.moveItem(at: temporaryURL, to: url)
            }
            try protectFile(at: url)
        } catch {
            try? fileManager.removeItem(at: temporaryURL)
            throw error
        }
    }

    public static func write(
        _ string: String,
        to url: URL,
        encoding: String.Encoding = .utf8
    ) throws {
        guard let data = string.data(using: encoding) else {
            throw CocoaError(
                .fileWriteInapplicableStringEncoding,
                userInfo: [NSFilePathErrorKey: url.path]
            )
        }
        try write(data, to: url)
    }
}
