//
//  TickerSocket.swift
//  KiteConnect
//
//  Created by Ankit Goyal on 2026/11/29.
//
//  Copyright (c) 2026 Ankit Goyal
//

import Foundation

/// Owns one WebSocket connection, from the HTTP upgrade to close.
final class TickerSocket: Sendable {
    private let session: URLSession
    private let task: URLSessionWebSocketTask
    private let termination: Task<KiteTickerError?, Never>

    private init(url: URL, upgrade: AsyncThrowingStream<Void, Error>.Continuation) {
        let ended = AsyncStream<KiteTickerError>.makeStream(bufferingPolicy: .bufferingOldest(1))
        let delegate = Delegate(upgrade: upgrade, termination: ended.continuation)
        session = URLSession(configuration: .ephemeral, delegate: delegate, delegateQueue: nil)
        task = session.webSocketTask(with: url)
        termination = Task {
            var events = ended.stream.makeAsyncIterator()
            return await events.next()
        }
    }

    deinit {
        termination.cancel()
        if task.state == .running {
            close()
        }
    }

    static func connect(to authenticatedURL: URL) async throws -> TickerSocket {
        try Task.checkCancellation()
        let upgrade = AsyncThrowingStream<Void, Error>.makeStream()
        let socket = TickerSocket(url: authenticatedURL, upgrade: upgrade.continuation)
        return try await withTaskCancellationHandler {
            socket.task.resume()
            var result = upgrade.stream.makeAsyncIterator()
            let opened: Void? = try await result.next()
            try Task.checkCancellation()
            guard opened != nil else { throw TickerSocket.failure(for: socket.task, error: nil) }
            return socket
        } onCancel: {
            socket.close()
        }
    }

    func send(_ command: TickerCommand) async throws {
        try Task.checkCancellation()
        let data = try JSONEncoder().encode(command)
        try await withTaskCancellationHandler {
            do {
                try await task.send(.string(String(decoding: data, as: UTF8.self)))
            } catch {
                throw Self.failure(for: task, error: error)
            }
        } onCancel: {
            close()
        }
    }

    func receive(onReceive: @Sendable () -> Void) async throws -> URLSessionWebSocketTask.Message {
        // The ticker owns shutdown and closes the socket to wake an active receive.
        try Task.checkCancellation()
        onReceive()
        do {
            return try await task.receive()
        } catch {
            throw await failure(after: error)
        }
    }

    func close() {
        task.cancel(with: .normalClosure, reason: nil)
    }

    func pingFailure() async -> KiteTickerError? {
        let reply = AsyncStream<KiteTickerError?>.makeStream(bufferingPolicy: .bufferingOldest(1))
        task.sendPing { [task] error in
            reply.continuation.yield(error.map { Self.failure(for: task, error: $0) })
            reply.continuation.finish()
        }
        // Foundation can drop the pong callback when a peer closes with a ping in flight.
        return await withTaskGroup(of: KiteTickerError?.self) { group in
            group.addTask {
                var replies = reply.stream.makeAsyncIterator()
                return await replies.next() ?? nil
            }
            group.addTask {
                do {
                    try await Task.sleep(for: .seconds(3))
                    return .transport(domain: NSURLErrorDomain, code: URLError.timedOut.rawValue)
                } catch {
                    return nil
                }
            }
            let failure = await group.next() ?? nil
            group.cancelAll()
            return failure
        }
    }

    func scheduleFailureClose() -> Task<Void, Never> {
        Task {
            do {
                try await Task.sleep(for: .seconds(1))
                close()
            } catch {
                // The receive resolved the failure.
            }
        }
    }

    func resolveReplayFailure(_ reported: KiteTickerError) async -> KiteTickerError {
        guard case .transport = reported, !Task.isCancelled else { return reported }
        let deadline = scheduleFailureClose()
        defer { deadline.cancel() }
        // A failed replay has no active reader to obtain the peer's close code.
        return await withTaskCancellationHandler {
            do {
                _ = try await receive {}
                return reported
            } catch let failure as KiteTickerError {
                return failure
            } catch {
                return reported
            }
        } onCancel: {
            close()
        }
    }

    func terminationFailure() async -> KiteTickerError? {
        await termination.value
    }

    private func failure(after error: any Error) async -> KiteTickerError {
        // Foundation can fail the I/O before making the peer's close code available.
        await termination.value ?? Self.failure(for: task, error: error)
    }

    static func authenticatedURL(apiKey: String, accessToken: String, url: URL) throws -> URL {
        guard !accessToken.isEmpty else { throw KiteTickerError.missingAccessToken }
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: true),
              let host = components.host, !host.isEmpty,
              components.user == nil, components.password == nil, components.fragment == nil,
              components.scheme == "wss" || (
                  components.scheme == "ws" && ["127.0.0.1", "::1", "[::1]"].contains(host)
              )
        else { throw KiteTickerError.invalidEndpoint }

        let unreserved = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        var query = (components.percentEncodedQueryItems ?? []).filter { item in
            let name = item.name.removingPercentEncoding
            return name != "api_key" && name != "access_token"
        }
        for (name, value) in [("api_key", apiKey), ("access_token", accessToken)] {
            guard let encoded = value.addingPercentEncoding(withAllowedCharacters: unreserved) else {
                throw KiteTickerError.invalidEndpoint
            }
            query.append(URLQueryItem(name: name, value: encoded))
        }
        components.percentEncodedQueryItems = query
        guard let authenticatedURL = components.url else { throw KiteTickerError.invalidEndpoint }
        return authenticatedURL
    }

    private static func failure(for task: URLSessionTask, error: (any Error)?) -> KiteTickerError {
        if let response = task.response as? HTTPURLResponse, response.statusCode != 101 {
            return .http(statusCode: response.statusCode)
        }
        if let socket = task as? URLSessionWebSocketTask, socket.closeCode != .invalid {
            return .socketClosed(code: socket.closeCode.rawValue)
        }
        let failure = (error ?? URLError(.networkConnectionLost)) as NSError
        return .transport(domain: failure.domain, code: failure.code)
    }

    private final class Delegate: NSObject, URLSessionWebSocketDelegate {
        let upgrade: AsyncThrowingStream<Void, Error>.Continuation
        let termination: AsyncStream<KiteTickerError>.Continuation

        init(
            upgrade: AsyncThrowingStream<Void, Error>.Continuation,
            termination: AsyncStream<KiteTickerError>.Continuation
        ) {
            self.upgrade = upgrade
            self.termination = termination
        }

        func urlSession(
            _: URLSession,
            webSocketTask _: URLSessionWebSocketTask,
            didOpenWithProtocol _: String?
        ) {
            upgrade.yield(())
            upgrade.finish()
        }

        func urlSession(
            _: URLSession,
            webSocketTask _: URLSessionWebSocketTask,
            didCloseWith closeCode: URLSessionWebSocketTask.CloseCode,
            reason _: Data?
        ) {
            termination.yield(.socketClosed(code: closeCode.rawValue))
            termination.finish()
        }

        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            didCompleteWithError error: (any Error)?
        ) {
            let failure = TickerSocket.failure(for: task, error: error)
            termination.yield(failure)
            termination.finish()
            upgrade.finish(throwing: failure)
            session.finishTasksAndInvalidate()
        }

        func urlSession(
            _: URLSession,
            task _: URLSessionTask,
            willPerformHTTPRedirection _: HTTPURLResponse,
            newRequest _: URLRequest,
            completionHandler: @escaping @Sendable (URLRequest?) -> Void
        ) {
            completionHandler(nil)
        }
    }
}

enum TickerCommand: Encodable {
    case subscribe([UInt32])
    case unsubscribe([UInt32])
    case mode(KiteTicker.Mode, [UInt32])

    private enum CodingKeys: String, CodingKey {
        case action = "a"
        case value = "v"
    }

    func encode(to encoder: any Encoder) throws {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case let .subscribe(tokens):
            try fields.encode("subscribe", forKey: .action)
            try fields.encode(tokens, forKey: .value)
        case let .unsubscribe(tokens):
            try fields.encode("unsubscribe", forKey: .action)
            try fields.encode(tokens, forKey: .value)
        case let .mode(mode, tokens):
            try fields.encode("mode", forKey: .action)
            var value = fields.nestedUnkeyedContainer(forKey: .value)
            try value.encode(mode.rawValue)
            try value.encode(tokens)
        }
    }
}
