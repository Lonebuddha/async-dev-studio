import Foundation

enum TerminalFileLink {
    private static let markdown = try! NSRegularExpression(
        pattern: #"\[[^\]\r\n]+\]\((?:<([^>]+)>|([^\s()]+))\)"#
    )
    private static let tokens = try! NSRegularExpression(
        pattern: #"`([^`]+)`|"([^"]+)"|'([^']+)'|(?:\\ |[^\s`"'<>\[\](){}|])+"#
    )
    private static let imagePaths = try! NSRegularExpression(
        pattern: #"(?i)(?<![\w:/])(?:file:///|(?:~|\.{1,2})?/)[^\r\n`"'<>|]*?\.(?:png|jpe?g|gif|webp|heic|heif|avif|bmp|tiff?|ico)(?![\w/])"#
    )
    private static let locationSuffix = try! NSRegularExpression(pattern: #":\d+(?::\d+)?$"#)

    static func target(in text: String, offset: Int, workingDirectory: String) -> URL? {
        let line = text as NSString
        let range = NSRange(location: 0, length: line.length)
        if let match = markdown.matches(in: text, range: range).first(where: {
            NSLocationInRange(offset, $0.range)
        }) {
            let destination = match.range(at: 1).location == NSNotFound ? match.range(at: 2) : match.range(at: 1)
            return existingFile(line.substring(with: destination), workingDirectory: workingDirectory)
        }
        guard let match = tokens.matches(in: text, range: range).first(where: {
            NSLocationInRange(offset, $0.range)
        }) else {
            return imagePath(in: text, range: range, offset: offset, workingDirectory: workingDirectory)
        }

        for index in 1...3 where match.range(at: index).location != NSNotFound {
            return existingFile(line.substring(with: match.range(at: index)), workingDirectory: workingDirectory)
        }
        let token = line.substring(with: match.range).replacingOccurrences(of: "\\ ", with: " ")
        let trimmed = String(token.reversed().drop(while: { ",;.".contains($0) }).reversed())
        return existingFile(token, workingDirectory: workingDirectory)
            ?? (trimmed == token ? nil : existingFile(trimmed, workingDirectory: workingDirectory))
            ?? imagePath(in: text, range: range, offset: offset, workingDirectory: workingDirectory)
    }

    private static func imagePath(in text: String, range: NSRange, offset: Int, workingDirectory: String) -> URL? {
        guard let match = imagePaths.matches(in: text, range: range).first(where: {
            NSLocationInRange(offset, $0.range)
        }) else { return nil }
        return existingFile((text as NSString).substring(with: match.range), workingDirectory: workingDirectory)
    }

    static func explicitTarget(_ link: String, workingDirectory: String) -> URL? {
        existingFile(link, workingDirectory: workingDirectory) ?? fileURL(link)
    }

    static func fileURL(_ value: String) -> URL? {
        guard let components = URLComponents(string: value),
              components.scheme?.lowercased() == "file",
              components.host.map({ $0.isEmpty || ["localhost", ProcessInfo.processInfo.hostName.lowercased()].contains($0.lowercased()) }) ?? true,
              components.user == nil, components.password == nil, components.port == nil,
              components.path.hasPrefix("/"), !components.path.contains("\0") else { return nil }
        return URL(fileURLWithPath: components.path)
    }

    private static func existingFile(_ value: String, workingDirectory: String) -> URL? {
        guard !value.isEmpty, !value.contains("\0") else { return nil }
        let suffix = locationSuffix.firstMatch(in: value, range: NSRange(value.startIndex..., in: value))
        let pathWithoutLocation = suffix.map { (value as NSString).substring(to: $0.range.location) }
        let paths = [value, pathWithoutLocation].compactMap { $0 }
        for candidate in paths + paths.compactMap({ path in
            guard !path.contains("://"), let decoded = path.removingPercentEncoding, decoded != path else { return nil }
            return decoded
        }) {
            guard !candidate.contains("\0") else { continue }
            let url: URL
            if let file = fileURL(candidate) {
                url = file
            } else {
                guard !candidate.contains("://"), candidate.contains("/") || candidate.contains(".") else { continue }
                let path = (candidate as NSString).expandingTildeInPath
                url = path.hasPrefix("/") ? URL(fileURLWithPath: path) :
                    URL(fileURLWithPath: workingDirectory, isDirectory: true).appendingPathComponent(path)
            }
            if (try? url.resolvingSymlinksInPath().resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true {
                return url.standardizedFileURL
            }
        }
        return nil
    }
}
