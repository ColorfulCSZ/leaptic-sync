import Foundation
import AVFoundation
import SwiftUI

// MARK: - 戒指遥控相机（App 内取景，戒指按键触发拍照）
// 触发事件由 DevicePushMonitor 分发（opcode 待真机确认，见调试日志页）。
@MainActor
final class CameraController: NSObject, ObservableObject, AVCapturePhotoCaptureDelegate {
    let session = AVCaptureSession()
    private let output = AVCapturePhotoOutput()
    private var input: AVCaptureDeviceInput?
    private var position: AVCaptureDevice.Position = .back
    private let sessionQueue = DispatchQueue(label: "camera.session")

    @Published var authorized = false
    @Published var isRunning = false
    @Published var lastPhoto: UIImage?
    @Published var lastSaveError: String?
    /// 最近一次触发时间（含来源标记）
    @Published var lastTrigger: Date?

    func configure() {
        AVCaptureDevice.requestAccess(for: .video) { [weak self] ok in
            Task { @MainActor in
                self?.authorized = ok
                if ok { self?.sessionQueue.async { self?.setupSession() } }
            }
        }
    }

    private func setupSession() {
        guard input == nil else { return }
        session.beginConfiguration()
        session.sessionPreset = .photo
        if let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: position),
           let inp = try? AVCaptureDeviceInput(device: device) {
            session.addInput(inp)
            input = inp
        }
        if session.canAddOutput(output) {
            session.addOutput(output)
        }
        session.commitConfiguration()
    }

    func start() {
        sessionQueue.async { [weak self] in
            guard let self, self.authorized, !self.session.isRunning else { return }
            self.session.startRunning()
            Task { @MainActor in self.isRunning = true }
        }
    }

    func stop() {
        sessionQueue.async { [weak self] in
            guard let self, self.session.isRunning else { return }
            self.session.stopRunning()
            Task { @MainActor in self.isRunning = false }
        }
    }

    func switchCamera() {
        sessionQueue.async { [weak self] in
            guard let self else { return }
            let newPos: AVCaptureDevice.Position = self.position == .back ? .front : .back
            guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: newPos),
                  let inp = try? AVCaptureDeviceInput(device: device) else { return }
            self.session.beginConfiguration()
            if let old = self.input { self.session.removeInput(old) }
            if self.session.canAddInput(inp) {
                self.session.addInput(inp)
                self.input = inp
                self.position = newPos
            } else if let old = self.input {
                self.session.addInput(old)
            }
            self.session.commitConfiguration()
        }
    }

    /// 拍一张（戒指触发或点按钮）
    func capture() {
        lastTrigger = Date()
        sessionQueue.async { [weak self] in
            guard let self, self.session.isRunning else { return }
            let settings = AVCapturePhotoSettings()
            self.output.capturePhoto(with: settings, delegate: self)
        }
    }

    nonisolated func photoOutput(_ output: AVCapturePhotoOutput,
                                 didFinishProcessingPhoto photo: AVCapturePhoto,
                                 error: Error?) {
        guard error == nil, let data = photo.fileDataRepresentation(),
              let img = UIImage(data: data) else { return }
        Task { @MainActor in
            self.lastPhoto = img
            UIImageWriteToSavedPhotosAlbum(img, self, #selector(self.saved(_:didFinishSavingWithError:contextInfo:)), nil)
        }
    }

    @objc private func saved(_ image: UIImage, didFinishSavingWithError error: Error?, contextInfo: UnsafeRawPointer) {
        Task { @MainActor in
            if let error {
                lastSaveError = error.localizedDescription
            } else {
                lastSaveError = nil
            }
        }
    }
}

// MARK: - 相机页

struct CameraView: View {
    @EnvironmentObject var monitor: DevicePushMonitor
    @EnvironmentObject var ble: BLESession
    @StateObject private var camera = CameraController()
    @Environment(\.dismiss) private var dismiss

    /// 武装戒指相机手势（CameraReq opcode 2：[4]=进入相机UI [5]=保持屏幕常亮）
    private func armRing() {
        guard DevicePushMonitor.cameraRemoteEnabled else { return }
        ble.send(FrameCodec.encodeRequest(opcode: .camera, payload: [0x04]))
        ble.send(FrameCodec.encodeRequest(opcode: .camera, payload: [0x05]))
    }

    /// 解除武装（[6]=结束）
    private func disarmRing() {
        ble.send(FrameCodec.encodeRequest(opcode: .camera, payload: [0x06]))
    }

    var body: some View {
        ZStack {
            if camera.authorized {
                CameraPreview(session: camera.session)
                    .ignoresSafeArea()
            } else {
                VStack(spacing: 12) {
                    Image(systemName: "camera.badge.ellipsis").font(.largeTitle)
                    Text("需要相机权限").font(.headline)
                    Text("设置 → 隐私与安全性 → 相机 → 打开 Leaptic 同步")
                        .font(.footnote).foregroundColor(.secondary)
                }
            }

            VStack {
                Spacer()
                if let img = camera.lastPhoto {
                    HStack {
                        Image(uiImage: img)
                            .resizable().scaledToFill()
                            .frame(width: 72, height: 72)
                            .clipShape(RoundedRectangle(cornerRadius: 10))
                            .overlay(RoundedRectangle(cornerRadius: 10).stroke(.white.opacity(0.6), lineWidth: 1))
                        VStack(alignment: .leading, spacing: 4) {
                            if let err = camera.lastSaveError {
                                Text("保存失败：\(err)").font(.caption).foregroundColor(.red)
                            } else {
                                Text("已保存到相册").font(.caption).foregroundColor(.white.opacity(0.9))
                            }
                            if let t = camera.lastTrigger {
                                Text("触发于 \(t.formatted(date: .omitted, time: .standard))")
                                    .font(.caption2).foregroundColor(.white.opacity(0.7))
                            }
                        }
                        Spacer()
                    }
                    .padding(10)
                    .background(.black.opacity(0.45))
                    .clipShape(RoundedRectangle(cornerRadius: 14))
                    .padding()
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .animation(.easeInOut(duration: 0.25), value: camera.lastPhoto)

            // 控制条
            VStack {
                HStack {
                    Button { dismiss() } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.title)
                            .foregroundStyle(.white, .black.opacity(0.4))
                    }
                    Spacer()
                    Button { camera.switchCamera() } label: {
                        Image(systemName: "arrow.triangle.2.circlepath.camera")
                            .font(.title)
                            .foregroundStyle(.white, .black.opacity(0.4))
                    }
                }
                .padding()
                Spacer()
                Button { camera.capture() } label: {
                    ZStack {
                        Circle().stroke(.white, lineWidth: 4).frame(width: 74, height: 74)
                        Circle().fill(.white).frame(width: 62, height: 62)
                    }
                }
                .padding(.bottom, 30)
            }
        }
        .statusBarHidden()
        .navigationTitle("")
        .navigationBarHidden(true)
        .onAppear {
            camera.configure()
            camera.start()
            monitor.onCameraTrigger = { camera.capture() }
            armRing()
        }
        .onDisappear {
            disarmRing()
            camera.stop()
            monitor.onCameraTrigger = nil
        }
        .onChange(of: camera.lastPhoto) { photo in
            // 拍完 4 秒后自动收起缩略图（仅当期间没有新照片）
            guard photo != nil else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 4) {
                if camera.lastPhoto === photo {
                    withAnimation { camera.lastPhoto = nil }
                }
            }
        }
    }
}

// MARK: - 取景层

struct CameraPreview: UIViewRepresentable {
    let session: AVCaptureSession

    final class PreviewView: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        var previewLayer: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }
    }

    func makeUIView(context: Context) -> PreviewView {
        let v = PreviewView()
        v.previewLayer.session = session
        v.previewLayer.videoGravity = .resizeAspectFill
        return v
    }

    func updateUIView(_ uiView: PreviewView, context: Context) {}
}
