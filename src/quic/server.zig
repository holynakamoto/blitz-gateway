// QUIC Server Implementation
// Handles UDP packets, connection management, and handshake orchestration

const std = @import("std");
const builtin = @import("builtin");
const packet = @import("packet.zig");
const connection = @import("connection.zig");
const handshake = @import("handshake.zig");
const udp = @import("udp.zig");
// const tls = @import("../tls/tls.zig"); // Temporarily disabled for picotls migration
const frames = @import("frames.zig");

// QUIC Server Connection
pub const QuicServerConnection = struct {
    quic_conn: connection.QuicConnection,
    handshake_mgr: handshake.QuicHandshake,
    client_addr: std.net.Ip4Address,
    allocator: std.mem.Allocator,
    state: ConnectionState,
    last_activity_ms: i64,

    pub const ConnectionState = enum {
        handshaking,
        connected,
        closed,
    };

    pub fn init(
        allocator: std.mem.Allocator,
        local_conn_id: []const u8,
        remote_conn_id: []const u8,
        client_addr: std.net.Ip4Address,
    ) !QuicServerConnection {
        const local_conn_id_mut = try allocator.dupe(u8, local_conn_id);
        errdefer allocator.free(local_conn_id_mut);
        const remote_conn_id_mut = try allocator.dupe(u8, remote_conn_id);
        errdefer allocator.free(remote_conn_id_mut);
        var quic_conn = connection.QuicConnection.init(allocator, local_conn_id_mut, remote_conn_id_mut);
        errdefer quic_conn.deinit();
        const handshake_mgr = try handshake.QuicHandshake.init(allocator, &quic_conn, local_conn_id_mut, remote_conn_id_mut);

        return QuicServerConnection{
            .quic_conn = quic_conn,
            .handshake_mgr = handshake_mgr,
            .client_addr = client_addr,
            .allocator = allocator,
            .state = .handshaking,
            .last_activity_ms = std.time.milliTimestamp(),
        };
    }

    pub fn deinit(self: *QuicServerConnection) void {
        self.handshake_mgr.deinit();
        self.quic_conn.deinit();
        // Free the duplicated connection IDs
        self.allocator.free(self.quic_conn.local_conn_id);
        self.allocator.free(self.quic_conn.remote_conn_id);
    }

    // Process incoming QUIC packet
    pub fn processPacket(
        self: *QuicServerConnection,
        data: []const u8,
        ssl: ?*anyopaque, // SSL* for TLS (created from SSL_CTX)
    ) !void {
        // Parse packet
        const parsed = try packet.Packet.parse(data, self.quic_conn.local_conn_id.len);

        switch (parsed) {
            .long => |long_pkt| {
                switch (long_pkt.packet_type) {
                    packet.PACKET_TYPE_INITIAL => {
                        // Extract CRYPTO frames from payload
                        // For now, assume payload contains CRYPTO frame data
                        try self.handshake_mgr.processInitialPacket(long_pkt.payload, @ptrCast(ssl));
                    },
                    packet.PACKET_TYPE_HANDSHAKE => {
                        // Process handshake packet
                        try self.handshake_mgr.processHandshakePacket(long_pkt.payload);
                    },
                    else => {
                        // Other packet types (0-RTT, RETRY)
                        return error.UnsupportedPacketType;
                    },
                }
            },
            .short => |_| {
                // Short header packets are used after handshake
                if (self.state != .connected) {
                    return error.InvalidPacketState;
                }
                // Process application data
                // TODO: Handle application data
            },
        }

        if (self.handshake_mgr.isComplete()) {
            self.state = .connected;
        }
    }

    // Generate response packet (for handshake)
    // Returns the number of bytes written to buf (QUIC packet ready to send)
    pub fn generateResponsePacket(
        self: *QuicServerConnection,
        packet_type: PacketType,
        buf: []u8,
    ) !usize {
        // Generate ServerHello wrapped in CRYPTO frame
        var crypto_frame_buf: [4096]u8 = undefined;
        const crypto_frame_len = try self.handshake_mgr.generateServerHello(&crypto_frame_buf);

        // Wrap CRYPTO frame in QUIC packet
        return switch (packet_type) {
            .initial => try packet.generateInitialPacket(
                self.quic_conn.remote_conn_id,
                self.quic_conn.local_conn_id,
                crypto_frame_buf[0..crypto_frame_len],
                buf,
            ),
            .handshake => try packet.generateHandshakePacket(
                self.quic_conn.remote_conn_id,
                self.quic_conn.local_conn_id,
                crypto_frame_buf[0..crypto_frame_len],
                buf,
            ),
        };
    }

    pub const PacketType = enum {
        initial,
        handshake,
    };
};

// QUIC Server
pub const QuicServer = struct {
    pub const max_connections: usize = 256;
    pub const max_handshakes_per_ip: usize = 32;
    pub const handshake_timeout_ms: i64 = 10_000;

    udp_fd: c_int,
    connections: std.HashMap([]const u8, *QuicServerConnection, ConnectionIdContext, std.hash_map.default_max_load_percentage),
    allocator: std.mem.Allocator,
    ssl_ctx: ?*anyopaque = null, // SSL_CTX* for TLS (context for creating SSL connections)

    const ConnectionIdContext = struct {
        pub fn hash(self: @This(), key: []const u8) u64 {
            _ = self;
            return std.hash_map.hashString(key);
        }
        pub fn eql(self: @This(), a: []const u8, b: []const u8) bool {
            _ = self;
            return std.mem.eql(u8, a, b);
        }
    };

    pub fn init(allocator: std.mem.Allocator, port: u16) !QuicServer {
        const udp_fd = try udp.createUdpSocket(port);

        return QuicServer{
            .udp_fd = udp_fd,
            .connections = std.HashMap([]const u8, *QuicServerConnection, ConnectionIdContext, std.hash_map.default_max_load_percentage).init(allocator),
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *QuicServer) void {
        var it = self.connections.iterator();
        while (it.next()) |entry| {
            entry.value_ptr.*.deinit();
            self.allocator.destroy(entry.value_ptr.*);
            self.allocator.free(entry.key_ptr.*);
        }
        self.connections.deinit();
        _ = c.close(self.udp_fd);
    }

    // Process incoming UDP packet
    pub fn handlePacket(
        self: *QuicServer,
        data: []const u8,
        client_addr: std.net.Ip4Address,
    ) !void {
        // Parse packet to get connection ID
        if (data.len == 0) {
            return;
        }

        const parsed = packet.Packet.parse(data, 8) catch |err| {
            std.log.debug("Failed to parse QUIC packet: {any}", .{err});
            return;
        };

        const conn = try self.getConnectionForPacket(parsed, client_addr);

        // TODO: Create SSL connection from SSL_CTX for this connection
        // For now, pass null (handshake will need to be initialized properly)
        try conn.processPacket(data, null);
    }

    pub fn getConnectionForPacket(
        self: *QuicServer,
        parsed: packet.Packet,
        client_addr: std.net.Ip4Address,
    ) !*QuicServerConnection {
        const now_ms = std.time.milliTimestamp();
        self.evictExpiredConnections(now_ms);

        switch (parsed) {
            .long => |long_packet| {
                if (self.connections.get(long_packet.src_conn_id)) |existing| {
                    return self.acceptExistingConnection(existing, client_addr, now_ms);
                }

                if (long_packet.packet_type != packet.PACKET_TYPE_INITIAL) {
                    return error.UnknownConnection;
                }

                return self.createConnection(long_packet.src_conn_id, client_addr, now_ms);
            },
            .short => |short_packet| {
                const existing = self.findConnectionByLocalId(short_packet.dest_conn_id) orelse {
                    return error.UnknownConnection;
                };
                return self.acceptExistingConnection(existing, client_addr, now_ms);
            },
        }
    }

    fn acceptExistingConnection(
        self: *QuicServer,
        existing: *QuicServerConnection,
        client_addr: std.net.Ip4Address,
        now_ms: i64,
    ) !*QuicServerConnection {
        _ = self;
        if (!sameClientIp(existing.client_addr, client_addr)) {
            return error.ConnectionAddressMismatch;
        }

        existing.client_addr = client_addr;
        existing.last_activity_ms = now_ms;
        return existing;
    }

    fn createConnection(
        self: *QuicServer,
        remote_conn_id: []const u8,
        client_addr: std.net.Ip4Address,
        now_ms: i64,
    ) !*QuicServerConnection {
        if (self.connections.count() >= max_connections) {
            return error.ConnectionLimitReached;
        }
        if (self.pendingHandshakesForIp(client_addr) >= max_handshakes_per_ip) {
            return error.SourceConnectionLimitReached;
        }

        // Generate local connection ID
        var local_conn_id: [8]u8 = undefined;
        std.crypto.random.bytes(&local_conn_id);

        // Create new connection
        const conn = try self.allocator.create(QuicServerConnection);
        errdefer self.allocator.destroy(conn);
        conn.* = try QuicServerConnection.init(
            self.allocator,
            &local_conn_id,
            remote_conn_id,
            client_addr,
        );
        errdefer conn.deinit();
        conn.last_activity_ms = now_ms;

        // Store connection (using remote_conn_id as key)
        const conn_id_copy = try self.allocator.dupe(u8, remote_conn_id);
        errdefer self.allocator.free(conn_id_copy);
        try self.connections.put(conn_id_copy, conn);

        return conn;
    }

    fn findConnectionByLocalId(self: *QuicServer, local_conn_id: []const u8) ?*QuicServerConnection {
        var iterator = self.connections.valueIterator();
        while (iterator.next()) |connection_ptr| {
            if (std.mem.eql(u8, connection_ptr.*.quic_conn.local_conn_id, local_conn_id)) {
                return connection_ptr.*;
            }
        }
        return null;
    }

    fn pendingHandshakesForIp(self: *QuicServer, client_addr: std.net.Ip4Address) usize {
        var count: usize = 0;
        var iterator = self.connections.valueIterator();
        while (iterator.next()) |connection_ptr| {
            if (connection_ptr.*.state == .handshaking and sameClientIp(connection_ptr.*.client_addr, client_addr)) {
                count += 1;
            }
        }
        return count;
    }

    fn evictExpiredConnections(self: *QuicServer, now_ms: i64) void {
        while (true) {
            var expired_id: ?[]const u8 = null;
            var iterator = self.connections.iterator();
            while (iterator.next()) |entry| {
                const conn = entry.value_ptr.*;
                const timed_out = conn.state == .handshaking and
                    now_ms >= conn.last_activity_ms and
                    now_ms - conn.last_activity_ms >= handshake_timeout_ms;
                if (conn.state == .closed or timed_out) {
                    expired_id = entry.key_ptr.*;
                    break;
                }
            }

            const connection_id = expired_id orelse return;
            self.removeConnection(connection_id);
        }
    }

    fn removeConnection(self: *QuicServer, connection_id: []const u8) void {
        if (self.connections.fetchRemove(connection_id)) |entry| {
            entry.value.deinit();
            self.allocator.destroy(entry.value);
            self.allocator.free(entry.key);
        }
    }
};

fn sameClientIp(a: std.net.Ip4Address, b: std.net.Ip4Address) bool {
    return a.sa.addr == b.sa.addr;
}

fn testServer(allocator: std.mem.Allocator) QuicServer {
    return QuicServer{
        .udp_fd = -1,
        .connections = std.HashMap(
            []const u8,
            *QuicServerConnection,
            QuicServer.ConnectionIdContext,
            std.hash_map.default_max_load_percentage,
        ).init(allocator),
        .allocator = allocator,
    };
}

fn testInitialPacket(source_connection_id: []const u8) packet.Packet {
    return packet.Packet{ .long = .{
        .packet_type = packet.PACKET_TYPE_INITIAL,
        .version = packet.QUIC_VERSION_1,
        .dest_conn_id = &[_]u8{},
        .src_conn_id = source_connection_id,
        .payload = &[_]u8{},
    } };
}

test "packet admission rejects unknown short headers and reuses valid connections" {
    var server = testServer(std.testing.allocator);
    defer server.deinit();

    const client = std.net.Ip4Address.init(.{ 192, 0, 2, 1 }, 4433);
    const unknown_id = [_]u8{0xaa} ** 8;
    const unknown_short = packet.Packet{ .short = .{
        .dest_conn_id = &unknown_id,
        .packet_number = 1,
        .payload = &[_]u8{},
    } };
    try std.testing.expectError(error.UnknownConnection, server.getConnectionForPacket(unknown_short, client));
    try std.testing.expectEqual(@as(usize, 0), server.connections.count());

    const unknown_handshake = packet.Packet{ .long = .{
        .packet_type = packet.PACKET_TYPE_HANDSHAKE,
        .version = packet.QUIC_VERSION_1,
        .dest_conn_id = &[_]u8{},
        .src_conn_id = &unknown_id,
        .payload = &[_]u8{},
    } };
    try std.testing.expectError(error.UnknownConnection, server.getConnectionForPacket(unknown_handshake, client));
    try std.testing.expectEqual(@as(usize, 0), server.connections.count());

    const remote_id = [_]u8{0x11} ** 8;
    const initial = testInitialPacket(&remote_id);
    const created = try server.getConnectionForPacket(initial, client);
    const reused = try server.getConnectionForPacket(initial, client);
    try std.testing.expect(created == reused);
    try std.testing.expectEqual(@as(usize, 1), server.connections.count());

    const known_short = packet.Packet{ .short = .{
        .dest_conn_id = created.quic_conn.local_conn_id,
        .packet_number = 2,
        .payload = &[_]u8{},
    } };
    try std.testing.expect(created == try server.getConnectionForPacket(known_short, client));
}

test "packet admission enforces per-source and global connection budgets" {
    var server = testServer(std.testing.allocator);
    defer server.deinit();

    const limited_client = std.net.Ip4Address.init(.{ 192, 0, 2, 2 }, 4433);
    for (0..QuicServer.max_handshakes_per_ip) |index| {
        var remote_id: [8]u8 = undefined;
        std.mem.writeInt(u64, &remote_id, @intCast(index), .big);
        _ = try server.getConnectionForPacket(testInitialPacket(&remote_id), limited_client);
    }

    const rejected_id = [_]u8{0xff} ** 8;
    try std.testing.expectError(
        error.SourceConnectionLimitReached,
        server.getConnectionForPacket(testInitialPacket(&rejected_id), limited_client),
    );

    var index = server.connections.count();
    while (index < QuicServer.max_connections) : (index += 1) {
        var remote_id: [8]u8 = undefined;
        std.mem.writeInt(u64, &remote_id, @intCast(index), .big);
        const client = std.net.Ip4Address.init(.{
            198,
            51,
            @truncate(index >> 8),
            @truncate(index),
        }, 4433);
        _ = try server.getConnectionForPacket(testInitialPacket(&remote_id), client);
    }

    const other_client = std.net.Ip4Address.init(.{ 203, 0, 113, 1 }, 4433);
    try std.testing.expectError(
        error.ConnectionLimitReached,
        server.getConnectionForPacket(testInitialPacket(&rejected_id), other_client),
    );
    try std.testing.expectEqual(QuicServer.max_connections, server.connections.count());
}

test "packet admission expires stale handshakes before accepting clients" {
    var server = testServer(std.testing.allocator);
    defer server.deinit();

    const client = std.net.Ip4Address.init(.{ 192, 0, 2, 3 }, 4433);
    const stale_id = [_]u8{0x21} ** 8;
    const stale = try server.getConnectionForPacket(testInitialPacket(&stale_id), client);
    stale.last_activity_ms = std.time.milliTimestamp() - QuicServer.handshake_timeout_ms;

    const fresh_id = [_]u8{0x22} ** 8;
    _ = try server.getConnectionForPacket(testInitialPacket(&fresh_id), client);
    try std.testing.expect(server.connections.get(&stale_id) == null);
    try std.testing.expect(server.connections.get(&fresh_id) != null);
    try std.testing.expectEqual(@as(usize, 1), server.connections.count());
}

const c = @cImport({
    @cInclude("unistd.h");
});
