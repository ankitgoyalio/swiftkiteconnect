//
//  KiteConnectClient.swift
//  KiteConnect
//
//  Created by Ankit Goyal on 2026/11/29.
//
//  Copyright (c) 2026 Ankit Goyal
//

import Foundation

/// A Kite Connect v3 client for an authenticated session owned by the caller.
public struct KiteConnectClient: Sendable {
    public static let defaultBaseURL = URL(string: "https://api.kite.trade")!

    let rest: RESTClient

    public init(
        apiKey: String,
        accessToken: String,
        baseURL: URL = Self.defaultBaseURL,
        session: URLSession = .shared
    ) {
        rest = RESTClient(apiKey: apiKey, accessToken: accessToken, baseURL: baseURL, session: session)
    }
}
