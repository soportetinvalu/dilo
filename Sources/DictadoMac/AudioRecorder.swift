import AVFoundation
import CoreMedia
import Foundation

enum RecorderError: LocalizedError {
    case noInput
    case cannotOpen(String)

    var errorDescription: String? {
        switch self {
        case .noInput: return "No hay ningún micrófono disponible."
        case .cannotOpen(let name): return "No se pudo abrir el micrófono «\(name)»."
        }
    }
}

/// Graba del micrófono y deja las muestras en el formato que espera Parakeet:
/// Float32, mono, 16 kHz. Todo queda en memoria; no se escribe audio a disco.
///
/// Usa una sesión de captura atada a ESE micrófono. Con AVAudioEngine, al elegir uno distinto
/// del predeterminado del sistema (por ejemplo, con unos audífonos Bluetooth conectados), el motor
/// seguía usando el formato del predeterminado y no llegaba sonido.
final class AudioRecorder: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate, @unchecked Sendable {
    static let sampleRate: Double = 16_000
    /// Tope de seguridad por si la tecla se queda "pegada": 2 minutos.
    static let maxSamples = Int(sampleRate) * 120

    /// Nivel de volumen 0...1 (se llama desde el hilo de audio).
    var onLevel: (@Sendable (Float) -> Void)?
    /// Se llama (una vez) cuando se alcanza el tiempo máximo.
    var onLimitReached: (@Sendable () -> Void)?

    private var session: AVCaptureSession?
    private let queue = DispatchQueue(label: "local.dictado.DictadoMac.audio")
    private let lock = NSLock()
    private var samples: [Float] = []
    private var limitNotified = false
    private(set) var isRecording = false

    /// El micrófono con ese UID; si está vacío o ya no está conectado, el predeterminado del sistema.
    static func captureDevice(uid: String) -> AVCaptureDevice? {
        if !uid.isEmpty {
            if let device = AVCaptureDevice(uniqueID: uid) { return device }
            if let name = AudioDevices.device(withUID: uid)?.name {
                let found = AVCaptureDevice.DiscoverySession(
                    deviceTypes: [.microphone, .external], mediaType: .audio, position: .unspecified
                ).devices.first { $0.localizedName == name }
                if let found { return found }
            }
        }
        return AVCaptureDevice.default(for: .audio)
    }

    /// Empieza a grabar. `deviceUID` vacío usa el micrófono predeterminado del sistema.
    func start(deviceUID: String) throws {
        guard !isRecording else { return }
        guard let device = Self.captureDevice(uid: deviceUID) else { throw RecorderError.noInput }
        guard let input = try? AVCaptureDeviceInput(device: device) else {
            throw RecorderError.cannotOpen(device.localizedName)
        }

        // Sesión nueva en cada grabación: evita arrastrar estado de un micrófono anterior.
        let session = AVCaptureSession()
        let output = AVCaptureAudioDataOutput()
        // El sistema entrega el audio ya convertido, sea cual sea el formato del micrófono.
        output.audioSettings = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: Self.sampleRate,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsNonInterleaved: false,
            AVLinearPCMIsBigEndianKey: false,
        ]
        guard session.canAddInput(input), session.canAddOutput(output) else {
            throw RecorderError.cannotOpen(device.localizedName)
        }
        session.addInput(input)
        session.addOutput(output)

        lock.lock()
        samples.removeAll(keepingCapacity: true)
        limitNotified = false
        lock.unlock()

        output.setSampleBufferDelegate(self, queue: queue)
        // Espera a que arranque: el sonido de inicio debe significar que ya está oyendo.
        session.startRunning()
        guard session.isRunning else { throw RecorderError.cannotOpen(device.localizedName) }
        self.session = session
        isRecording = true
    }

    /// Para de grabar y devuelve todas las muestras (16 kHz, mono, Float32).
    func stop() -> [Float] {
        guard isRecording, let session else { return [] }
        session.stopRunning()
        queue.sync {}      // termina de guardar el último bloque que ya había llegado
        self.session = nil
        isRecording = false

        lock.lock()
        let result = samples
        samples.removeAll(keepingCapacity: false)
        lock.unlock()
        return result
    }

    /// Se ejecuta en la cola de audio: acumula el bloque y avisa el nivel.
    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let block = CMSampleBufferGetDataBuffer(sampleBuffer) else { return }
        let frames = CMBlockBufferGetDataLength(block) / MemoryLayout<Float>.size
        guard frames > 0 else { return }
        var chunk = [Float](repeating: 0, count: frames)
        guard CMBlockBufferCopyDataBytes(
            block, atOffset: 0, dataLength: frames * MemoryLayout<Float>.size, destination: &chunk
        ) == kCMBlockBufferNoErr else { return }

        // Nivel RMS para el indicador visual.
        var sum: Float = 0
        for value in chunk { sum += value * value }
        let rms = (sum / Float(frames)).squareRoot()
        onLevel?(min(1, rms * 8))

        lock.lock()
        var notifyLimit = false
        if samples.count + frames <= Self.maxSamples {
            samples.append(contentsOf: chunk)
        } else if !limitNotified {
            limitNotified = true
            notifyLimit = true
        }
        lock.unlock()

        if notifyLimit { onLimitReached?() }
    }
}
