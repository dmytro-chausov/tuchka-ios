import AVFoundation
import PDFKit
import SwiftUI
import UIKit
import UniformTypeIdentifiers
import VisionKit

/// Имя для нового снимка, записи или скана.
func captureName(_ kind: String, _ ext: String) -> String { "\(kind) \(PhotoOptions.format(PhotoOptions.defaultMask, .now)).\(ext)" }

private func temporaryFile(_ name: String) throws -> URL {
    let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    return folder.appending(path: name)
}

/// Камера iPhone: снимок или видео уходит в открытую папку.
struct CameraView: UIViewControllerRepresentable {
    let done: (URL?) -> Void

    static var isAvailable: Bool { UIImagePickerController.isSourceTypeAvailable(.camera) }

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController()
        picker.sourceType = .camera
        picker.mediaTypes = [UTType.image.identifier, UTType.movie.identifier]
        picker.videoQuality = .typeHigh
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ controller: UIImagePickerController, context: Context) {}
    func makeCoordinator() -> Coordinator { Coordinator(done: done) }

    final class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        let done: (URL?) -> Void
        init(done: @escaping (URL?) -> Void) { self.done = done }

        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) { done(nil) }

        func imagePickerController(_ picker: UIImagePickerController, didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
            let keep = AppSettings.shared.savesToCameraRoll
            if let movie = info[.mediaURL] as? URL, let copy = try? temporaryFile(captureName(tr("Видео"), movie.pathExtension.lowercased())) {
                guard (try? FileManager.default.copyItem(at: movie, to: copy)) != nil else { return done(nil) }
                if keep { UISaveVideoAtPathToSavedPhotosAlbum(movie.path, nil, nil, nil) }
                return done(copy)
            }
            guard let image = info[.originalImage] as? UIImage, let data = image.jpegData(compressionQuality: 0.92),
                  let file = try? temporaryFile(captureName(tr("Снимок"), "jpg")), (try? data.write(to: file)) != nil else { return done(nil) }
            if keep { UIImageWriteToSavedPhotosAlbum(image, nil, nil, nil) }
            done(file)
        }
    }
}

/// Сканер документов iPhone: все страницы складываются в один PDF.
struct ScannerView: UIViewControllerRepresentable {
    let done: (URL?) -> Void

    static var isAvailable: Bool { VNDocumentCameraViewController.isSupported }

    func makeUIViewController(context: Context) -> VNDocumentCameraViewController {
        let scanner = VNDocumentCameraViewController()
        scanner.delegate = context.coordinator
        return scanner
    }

    func updateUIViewController(_ controller: VNDocumentCameraViewController, context: Context) {}
    func makeCoordinator() -> Coordinator { Coordinator(done: done) }

    final class Coordinator: NSObject, VNDocumentCameraViewControllerDelegate {
        let done: (URL?) -> Void
        init(done: @escaping (URL?) -> Void) { self.done = done }

        func documentCameraViewControllerDidCancel(_ controller: VNDocumentCameraViewController) { done(nil) }
        func documentCameraViewController(_ controller: VNDocumentCameraViewController, didFailWithError error: Error) { done(nil) }

        func documentCameraViewController(_ controller: VNDocumentCameraViewController, didFinishWith scan: VNDocumentCameraScan) {
            guard scan.pageCount > 0 else { return done(nil) }
            done(try? Self.pdf((0..<scan.pageCount).map(scan.imageOfPage)))
        }

        static func pdf(_ pages: [UIImage]) throws -> URL {
            let document = PDFDocument()
            for (index, page) in pages.enumerated() {
                // Без сжатия одна страница занимала бы десятки мегабайт.
                let small = page.jpegData(compressionQuality: 0.6).flatMap(UIImage.init(data:)) ?? page
                if let sheet = PDFPage(image: small) { document.insert(sheet, at: index) }
            }
            let file = try temporaryFile(captureName(tr("Скан"), "pdf"))
            guard document.write(to: file) else { throw CocoaError(.fileWriteUnknown) }
            return file
        }
    }
}

/// Диктофон: запись уходит в открытую папку.
struct RecorderView: View {
    let done: (URL) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var recorder: AVAudioRecorder?
    @State private var started: Date?
    @State private var problem: String?

    var body: some View {
        VStack(spacing: 28) {
            Text(tr("Диктофон")).font(.headline)
            if let problem {
                Text(problem).font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
            } else if let started {
                Text(started, style: .timer).font(.system(size: 52, weight: .light)).monospacedDigit().contentTransition(.numericText())
            } else {
                Text("0:00").font(.system(size: 52, weight: .light)).monospacedDigit().foregroundStyle(.tertiary)
            }
            Button { if recorder == nil { Task { await start() } } else { finish() } } label: {
                ZStack {
                    Circle().stroke(.quaternary, lineWidth: 4).frame(width: 78, height: 78)
                    RoundedRectangle(cornerRadius: recorder == nil ? 32 : 8).fill(.red).frame(width: recorder == nil ? 64 : 34, height: recorder == nil ? 64 : 34)
                }
                .animation(.snappy, value: recorder == nil)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(recorder == nil ? tr("Начать запись") : tr("Закончить и отправить"))
            Text(recorder == nil ? tr("Нажмите, чтобы начать") : tr("Нажмите ещё раз, и запись уйдёт на сервер")).font(.footnote).foregroundStyle(.secondary)
        }
        .padding(28)
        .frame(maxWidth: .infinity)
        .presentationDetents([.height(340)])
        .interactiveDismissDisabled(recorder != nil)
        .onDisappear(perform: discard)
    }

    private func start() async {
        guard await AVAudioApplication.requestRecordPermission() else {
            problem = tr("Нет доступа к микрофону. Его можно дать в настройках iPhone.")
            return
        }
        do {
            try AVAudioSession.sharedInstance().setCategory(.playAndRecord, mode: .default)
            try AVAudioSession.sharedInstance().setActive(true)
            let new = try AVAudioRecorder(url: temporaryFile(captureName(tr("Запись"), "m4a")), settings: [
                AVFormatIDKey: Int(kAudioFormatMPEG4AAC), AVSampleRateKey: 44100, AVNumberOfChannelsKey: 1,
                AVEncoderAudioQualityKey: AVAudioQuality.high.rawValue,
            ])
            guard new.record() else { throw CocoaError(.fileWriteUnknown) }
            recorder = new
            started = .now
        } catch { problem = tr("Микрофон сейчас занят. Попробуйте ещё раз.") }
    }

    private func finish() {
        guard let recorder else { return }
        recorder.stop()
        self.recorder = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        done(recorder.url)
        dismiss()
    }

    private func discard() {
        guard let recorder else { return }
        recorder.stop()
        recorder.deleteRecording()
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }
}
