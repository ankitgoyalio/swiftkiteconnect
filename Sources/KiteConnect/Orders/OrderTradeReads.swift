//
//  OrderTradeReads.swift
//  KiteConnect
//
//  Created by Ankit Goyal on 2026/11/29.
//
//  Copyright (c) 2026 Ankit Goyal
//

public extension KiteConnectClient {
    /// Retrieves the current day's order book, including open and executed orders.
    func orders() async throws -> [Order] {
        try await rest.send(.init(.get, path: ["orders"]))
    }

    /// Retrieves the order's state history in the sequence returned by Kite.
    func orderHistory(orderID: String) async throws -> [Order] {
        try await rest.send(.init(.get, path: ["orders", orderID]))
    }

    /// Retrieves all trades executed during the current day.
    func trades() async throws -> [Trade] {
        try await rest.send(.init(.get, path: ["trades"]))
    }

    /// Retrieves the trades executed for a particular order.
    func orderTrades(orderID: String) async throws -> [Trade] {
        try await rest.send(.init(.get, path: ["orders", orderID, "trades"]))
    }
}
