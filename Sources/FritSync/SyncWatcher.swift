import Foundation
#if canImport(Darwin)
import Darwin
#endif

/// 文件原子替换后 inode 会变，因此监听目录。低频轮询也覆盖监听建立前和目录重建时的间隙。
final class SyncWatcher {
    private let timer: DispatchSourceTimer
    #if canImport(Darwin)
    private var source: DispatchSourceFileSystemObject?
    #endif

    init(folder: URL, onChange: @escaping @Sendable () -> Void) {
        timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        timer.schedule(deadline: .now() + 30, repeating: 30, leeway: .seconds(3))
        timer.setEventHandler(handler: onChange)
        timer.resume()
        #if canImport(Darwin)
        let fd = open(folder.path, O_EVTONLY)
        if fd >= 0 {
            let source = DispatchSource.makeFileSystemObjectSource(
                fileDescriptor: fd, eventMask: [.write, .rename, .delete, .attrib, .extend], queue: .global(qos: .utility))
            source.setEventHandler(handler: onChange)
            source.setCancelHandler { close(fd) }
            source.resume()
            self.source = source
        }
        #endif
    }

    deinit {
        timer.cancel()
        #if canImport(Darwin)
        source?.cancel()
        #endif
    }
}
