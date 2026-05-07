#!/usr/bin/env swift
// CrispDictate.swift — Push-to-talk dictation via CrispASR + Granite-Speech-4.1
//
// Hold Right-Option (⌥) to record, release to transcribe and paste at cursor.
//
// Usage:
//   swift CrispDictate.swift
//   swift CrispDictate.swift http://localhost:8080
//   swift CrispDictate.swift http://localhost:8080 --vocab "kubectl Kubernetes etcd"
//
// First-run permissions (macOS will prompt automatically):
//   Accessibility  — System Settings → Privacy & Security → Accessibility
//   Microphone     — System Settings → Privacy & Security → Microphone

import AVFoundation
import AppKit
import CoreGraphics
import Foundation

// ── Config ────────────────────────────────────────────────────────────────────

var serverBase = "http://localhost:8080"
var customVocab = ""

let argv = Array(CommandLine.arguments.dropFirst())
for (i, arg) in argv.enumerated() {
    if arg.hasPrefix("http")            { serverBase  = arg }
    if arg == "--vocab", i + 1 < argv.count { customVocab = argv[i + 1] }
}

let transcribeURL = URL(string: "\(serverBase)/v1/audio/transcriptions")!

// 16 kHz mono float32 — what Granite-Speech-4.1 expects
let captureFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32,
                                  sampleRate: 16_000,
                                  channels: 1,
                                  interleaved: false)!

// ── Dictator ──────────────────────────────────────────────────────────────────

final class Dictator {
    private let engine  = AVAudioEngine()
    private var samples = [Float]()
    private(set) var recording = false

    // Start buffering mic audio
    func startRecording() {
        guard !recording else { return }
        samples.removeAll(keepingCapacity: true)

        let input = engine.inputNode
        // AVAudioEngine automatically inserts a resampler when the tap format
        // differs from the hardware format, so we always get 16 kHz mono.
        input.installTap(onBus: 0, bufferSize: 4096, format: captureFormat) { [weak self] buf, _ in
            guard let ch = buf.floatChannelData else { return }
            self?.samples.append(
                contentsOf: UnsafeBufferPointer(start: ch[0], count: Int(buf.frameLength)))
        }

        do {
            try engine.start()
            recording = true
            fputs("🎙  Recording — release Right-Option to finish\n", stderr)
        } catch {
            fputs("ERROR: audio engine failed to start: \(error)\n", stderr)
            input.removeTap(onBus: 0)
        }
    }

    // Stop recording and ship audio to the server
    func stopAndTranscribe() {
        guard recording else { return }
        recording = false
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        fputs("⏹  Sending \(samples.count / 16_000)s of audio to server…\n", stderr)

        guard !samples.isEmpty, let wav = encodeWAV(samples) else {
            fputs("Nothing recorded.\n", stderr); return
        }
        postToServer(wav)
    }

    // ── WAV encoder (float32 → 16-bit PCM) ───────────────────────────────────

    private func encodeWAV(_ pcm: [Float]) -> Data? {
        let byteCount = pcm.count * 2          // 16-bit = 2 bytes/sample
        let sampleRate = 16_000
        var d = Data(capacity: 44 + byteCount)

        func le<T: FixedWidthInteger>(_ v: T) {
            var x = v.littleEndian
            withUnsafeBytes(of: &x) { d.append(contentsOf: $0) }
        }
        func cc(_ s: StaticString) { s.withUTF8Buffer { d.append(contentsOf: $0) } }

        cc("RIFF"); le(UInt32(36 + byteCount))
        cc("WAVE")
        cc("fmt "); le(UInt32(16)); le(UInt16(1)); le(UInt16(1))   // PCM, mono
        le(UInt32(sampleRate)); le(UInt32(sampleRate * 2))          // byte rate
        le(UInt16(2)); le(UInt16(16))                               // block align, bits
        cc("data"); le(UInt32(byteCount))

        for s in pcm {
            le(Int16(max(-32_768, min(32_767, Int(s * 32_767)))))
        }
        return d
    }

    // ── HTTP multipart POST ───────────────────────────────────────────────────

    private func postToServer(_ wav: Data) {
        let boundary = "CrispDictate\(UInt32.random(in: .min ... .max))"
        var body = Data()

        func textPart(_ name: String, _ value: String) {
            let header = "--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n"
            body.append(contentsOf: header.utf8)
            body.append(contentsOf: value.utf8)
            body.append(contentsOf: "\r\n".utf8)
        }

        // Audio file part
        let filePart = "--\(boundary)\r\nContent-Disposition: form-data; name=\"file\";"
                     + " filename=\"audio.wav\"\r\nContent-Type: audio/wav\r\n\r\n"
        body.append(contentsOf: filePart.utf8)
        body.append(wav)
        body.append(contentsOf: "\r\n".utf8)

        textPart("response_format", "json")
        // 'prompt' biases the Granite decoder toward domain vocabulary
        if !customVocab.isEmpty { textPart("prompt", customVocab) }

        body.append(contentsOf: "--\(boundary)--\r\n".utf8)

        var req = URLRequest(url: transcribeURL, timeoutInterval: 60)
        req.httpMethod = "POST"
        req.setValue("multipart/form-data; boundary=\(boundary)",
                     forHTTPHeaderField: "Content-Type")
        req.httpBody = body

        URLSession.shared.dataTask(with: req) { [weak self] data, _, error in
            if let error {
                fputs("Server error: \(error.localizedDescription)\n", stderr); return
            }
            guard let data,
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let text = (json["text"] as? String)?.trimmingCharacters(in: .whitespaces),
                  !text.isEmpty else {
                fputs("No transcript returned.\n", stderr); return
            }
            fputs("→ \(text)\n", stderr)
            DispatchQueue.main.async { self?.pasteAtCursor(text + " ") }
        }.resume()
    }

    // ── Paste at cursor via Cmd+V ─────────────────────────────────────────────
    // Saves and restores the previous clipboard contents.

    func pasteAtCursor(_ text: String) {
        let pb = NSPasteboard.general
        let saved = pb.string(forType: .string)

        pb.clearContents()
        pb.setString(text, forType: .string)

        let src = CGEventSource(stateID: .hidSystemState)
        for down in [true, false] {
            let ev = CGEvent(keyboardEventSource: src, virtualKey: 9 /* V */, keyDown: down)!
            ev.flags = .maskCommand
            ev.post(tap: .cgAnnotatedSessionEventTap)
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            pb.clearContents()
            if let s = saved { pb.setString(s, forType: .string) }
        }
    }
}

// ── Global event tap — Right-Option (⌥) = push-to-talk ───────────────────────

let dictator = Dictator()

let tapCallback: CGEventTapCallBack = { _, type, event, refcon in
    guard type == .flagsChanged else { return Unmanaged.passRetained(event) }
    let d = Unmanaged<Dictator>.fromOpaque(refcon!).takeUnretainedValue()

    // kVK_RightOption = 61
    if event.getIntegerValueField(.keyboardEventKeycode) == 61 {
        if event.flags.contains(.maskAlternate) {
            d.startRecording()
        } else {
            d.stopAndTranscribe()
        }
    }
    return Unmanaged.passRetained(event)
}

guard let tap = CGEvent.tapCreate(
    tap: .cgSessionEventTap,
    place: .headInsertEventTap,
    options: .defaultTap,
    eventsOfInterest: CGEventMask(1 << CGEventType.flagsChanged.rawValue),
    callback: tapCallback,
    userInfo: Unmanaged.passRetained(dictator).toOpaque()
) else {
    fputs("""
    ERROR: Cannot create event tap.
    Grant Accessibility access: System Settings → Privacy & Security → Accessibility
    Then relaunch the script.
    \n
    """, stderr)
    exit(1)
}

CFRunLoopAddSource(CFRunLoopGetMain(),
                   CFMachPortCreateRunLoopSource(nil, tap, 0),
                   .commonModes)
CGEvent.tapEnable(tap: tap, enable: true)

fputs("""
CrispDictate ready
  server : \(transcribeURL)
  vocab  : \(customVocab.isEmpty ? "(none)" : customVocab)
  hotkey : hold Right-Option (⌥) to record, release to transcribe

""", stderr)

RunLoop.main.run()
