#!/usr/bin/env python3
"""WMMT3DX versus server: multi-room lobby, matchmaking queue, and race packet relay.

Run it on a computer the devices can reach (a VPS, or a forwarded UDP port range):
    python3 vs_server.py [port]        (default port 27015; rooms use port+1..port+64)
then enter this computer's IP address on each device's VERSUS screen (or use FIND MATCH).
Up to 4 players per room.

Protocol (UDP, little-endian), every datagram starts with b"WV", version 1, type:
  1 HELLO        c->s  u32 id, u8 status (0 lobby, 1 racing, 2.. the area vote: menu.h
                       MENU_VS_CHOOSING ..), char name[16], u8 n, profile[n]
                       (sent twice a second; a client silent for 6 s is dropped)
  2 LOBBY        s->c  u8 players, u8 your slot, u8 host slot, u8 ramp, u8 km, u32 race id,
                       then per player: u8 slot, u32 id, u8 status, char name[16], u8 n, profile[n]
  3 START        c->s  u8 ramp, u8 km, u8 song + 2 (the host's: the players in the lobby race,
                       all with its BGM)
  4 GO           s->c  u32 race id, u32 seed, u8 ramp, u8 km, u8 machines, u8 your PCB,
                       then per machine: u8 pcb, u32 id, char name[16], u8 n, profile[n];
                       then u8 song + 2 (0: none sent)
  5 RACE         c->s  u32 race id, u8 pcb, packet [, u16 the sender's round trip ms]
                       (relayed as it is to the race's other machines)
  6 BYE          c->s  u32 id
  7 DISCOVER     c->s  (LAN only, src/vs_host.c)
  8 OFFER        s->c  (LAN only, src/vs_host.c)
  9 CLOSED       s->c  (LAN/online host only, src/vs_host.c)
 10 PING         c->s  u32 id, u32 timestamp_ms
 11 PONG         s->c  u32 id, u32 timestamp_ms
 12 MATCH_REQ    c->s  u32 id, u8 build (VS_BUILD)
 13 MATCH_OK     s->c  u16 port
 14 MATCH_CANCEL c->s  u32 id
"""
import random
import select
import socket
import struct
import sys
import time

MAGIC = b"WV\x01"
HELLO, LOBBY, START, GO, RACE, BYE = 1, 2, 3, 4, 5, 6
PING, PONG = 10, 11
MATCH_REQ, MATCH_OK, MATCH_CANCEL = 12, 13, 14
MAX_PLAYERS = 4
MAX_ROOMS = 64
TIMEOUT = 6.0
TIMEOUT_RACING = 20.0  # a player loading or racing (status 1): its device may stall a while at the start


class Player:
    def __init__(self, pid, addr):
        self.id = pid
        self.addr = addr
        self.status = 0
        self.name = b""
        self.profile = b""
        self.seen = time.time()
        self.race = 0  # the race id it was sent GO for
        self.pcb = 0


class Room:
    def __init__(self, sock, port, build=None):
        self.sock = sock
        self.port = port
        self.build = build  # None for the default manual-connect room on base_port
        self.players = []   # in join order: slot = index
        self.ramp = 0
        self.km = 13
        self.race_id = 0
        self.races = {}     # race id -> list of (pcb, Player)
        self.relayed = 0
        self.created = time.time()
        self.last_active = self.created
        self.pending_joins = 0  # players assigned by matchmaker not yet HELLO'd
        self.pending_until = 0.0

    def is_open_for_match(self, build, now):
        if self.build != build:
            return False
        if any(p.status == 1 for p in self.players):
            return False
        pending = self.pending_joins if now < self.pending_until else 0
        return 0 < len(self.players) + pending < MAX_PLAYERS

    def lobby_to(self, p):
        host = 0
        body = struct.pack("<BBBBBI", len(self.players), self.players.index(p), host, self.ramp, self.km, self.race_id)
        for i, q in enumerate(self.players):
            body += struct.pack("<BIB16sB", i, q.id, q.status, q.name, len(q.profile)) + q.profile
        self.sock.sendto(MAGIC + bytes([LOBBY]) + body, p.addr)

    def lobby_all(self):
        for p in self.players:
            self.lobby_to(p)

    def handle_packet(self, data, addr, now):
        if not data or len(data) < 4 or data[:3] != MAGIC:
            return
        kind, body = data[3], data[4:]
        if kind == PING:
            if len(body) >= 8:
                self.sock.sendto(MAGIC + bytes([PONG]) + body[:8], addr)
            return
        sender = next((p for p in self.players if p.addr == addr), None)
        if kind == RACE:
            if len(body) < 5 or not sender:
                return
            rid, _pcb = struct.unpack_from("<IB", body)
            sender.seen = now
            self.last_active = now
            for _q_pcb, q in self.races.get(rid, ()):
                if q is not sender and q in self.players:
                    self.sock.sendto(data, q.addr)
                    self.relayed += 1
            return
        if kind == HELLO:
            if len(body) < 22:
                return
            pid, status, name, n = struct.unpack_from("<IB16sB", body)
            profile = body[22:22 + n]
            p = next((q for q in self.players if q.id == pid), None)
            if p is None:
                if len(self.players) >= MAX_PLAYERS:
                    return
                p = Player(pid, addr)
                self.players.append(p)
                if self.pending_joins > 0:
                    self.pending_joins -= 1
                print("[port %d] %s joined from %s:%d (%d players)" % (
                    self.port, name.rstrip(b"\0").decode("latin-1"), addr[0], addr[1], len(self.players)), flush=True)
            changed = (p.status, p.name, p.profile, p.addr) != (status, name, profile, addr)
            p.addr, p.status, p.name, p.profile, p.seen = addr, status, name, profile, now
            self.last_active = now
            if changed:
                self.lobby_all()
            else:
                self.lobby_to(p)
            return
        if kind == START:
            if not sender or self.players.index(sender) != 0 or len(body) < 2 or len(self.players) < 2:
                return
            ramp, km = body[0], body[1]
            song = body[2] if len(body) >= 3 else 0
            self.race_id = (self.race_id + 1) & 0xffffffff or 1
            seed = random.getrandbits(31)
            machines = list(self.players)
            self.races[self.race_id] = [(i, p) for i, p in enumerate(machines)]
            for old in [r for r in self.races if r < self.race_id - 4]:
                del self.races[old]
            print("[port %d] race %d: ramp %d, %d km, %d players" % (
                self.port, self.race_id, ramp, km, len(machines)), flush=True)
            for i, p in enumerate(machines):
                p.race, p.pcb, p.status = self.race_id, i, 1
                body_go = struct.pack("<IIBBBB", self.race_id, seed, ramp, km, len(machines), i)
                for j, q in enumerate(machines):
                    body_go += struct.pack("<BI16sB", j, q.id, q.name, len(q.profile)) + q.profile
                body_go += bytes([song])
                for _ in range(3):  # UDP: say it more than once; clients take the first
                    self.sock.sendto(MAGIC + bytes([GO]) + body_go, p.addr)
            return
        if kind == BYE and sender:
            print("[port %d] %s left" % (self.port, sender.name.rstrip(b"\0").decode("latin-1")), flush=True)
            self.players.remove(sender)
            self.lobby_all()

    def tick(self, now):
        gone = [p for p in self.players if now - p.seen > (TIMEOUT_RACING if p.status == 1 else TIMEOUT)]
        for p in gone:
            print("[port %d] %s left (timed out)" % (
                self.port, p.name.rstrip(b"\0").decode("latin-1")), flush=True)
            self.players.remove(p)
        if gone:
            self.lobby_all()


def bind_room_socket(base_port, used_ports):
    for offset in range(1, MAX_ROOMS + 1):
        port = base_port + offset
        if port in used_ports:
            continue
        s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        try:
            s.bind(("0.0.0.0", port))
            return s, port
        except OSError:
            s.close()
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    s.bind(("0.0.0.0", 0))
    return s, s.getsockname()[1]


def main():
    base_port = int(sys.argv[1]) if len(sys.argv) > 1 else 27015
    main_sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    main_sock.bind(("0.0.0.0", base_port))
    try:
        probe = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        probe.connect(("10.255.255.255", 1))
        ip = probe.getsockname()[0]
        probe.close()
    except OSError:
        ip = "?"
    print("WMMT3DX versus + matchmaking server on %s port %d (rooms %d-%d)" % (
        ip, base_port, base_port + 1, base_port + MAX_ROOMS), flush=True)

    default_room = Room(main_sock, base_port, build=None)
    match_rooms = []  # list of Room
    queues = {}       # build -> dict of pid -> (addr, last_seen)
    last_report = time.time()

    def send_match_ok(addr, port):
        pkt = MAGIC + bytes([MATCH_OK]) + struct.pack("<H", port)
        for _ in range(3):
            main_sock.sendto(pkt, addr)

    while True:
        socks = [main_sock] + [r.sock for r in match_rooms]
        readable, _, _ = select.select(socks, [], [], 0.5)
        now = time.time()

        sock_to_room = {r.sock: r for r in match_rooms}
        for rs in readable:
            try:
                data, addr = rs.recvfrom(4096)
            except OSError:
                continue
            if rs is main_sock:
                if len(data) >= 4 and data[:3] == MAGIC:
                    kind, body = data[3], data[4:]
                    if kind == MATCH_REQ and len(body) >= 5:
                        pid, build = struct.unpack_from("<IB", body)
                        q = queues.setdefault(build, {})
                        q[pid] = (addr, now)
                        # 1. Try to backfill an open matchmade lobby for the same build
                        open_room = next((r for r in match_rooms if r.is_open_for_match(build, now)), None)
                        if open_room is not None:
                            open_room.pending_joins += 1
                            open_room.pending_until = now + 5.0
                            del q[pid]
                            print("[match] backfill pid %08x (build %d) -> room port %d" % (
                                pid, build, open_room.port), flush=True)
                            send_match_ok(addr, open_room.port)
                        # 2. Otherwise pair 2..4 queued players into a new room
                        elif len(q) >= 2:
                            used = {r.port for r in match_rooms}
                            rsock, rport = bind_room_socket(base_port, used)
                            room = Room(rsock, rport, build=build)
                            matched = list(q.items())[:MAX_PLAYERS]
                            room.pending_joins = len(matched)
                            room.pending_until = now + 5.0
                            match_rooms.append(room)
                            for m_pid, (m_addr, _) in matched:
                                del q[m_pid]
                                send_match_ok(m_addr, rport)
                            print("[match] created room port %d (build %d, %d players)" % (
                                rport, build, len(matched)), flush=True)
                        continue
                    if kind == MATCH_CANCEL and len(body) >= 4:
                        pid = struct.unpack_from("<I", body)[0]
                        for q in queues.values():
                            q.pop(pid, None)
                        continue
                default_room.handle_packet(data, addr, now)
            else:
                room = sock_to_room.get(rs)
                if room:
                    room.handle_packet(data, addr, now)

        # Expire stale matchmaking queue entries
        for build, q in list(queues.items()):
            stale = [pid for pid, (_, seen) in q.items() if now - seen > TIMEOUT]
            for pid in stale:
                del q[pid]

        # Tick rooms and clean up empty matchmade rooms
        default_room.tick(now)
        for r in list(match_rooms):
            r.tick(now)
            if not r.players and now - r.created > 15.0 and now - r.last_active > 10.0:
                print("[match] closing empty room port %d" % r.port, flush=True)
                r.sock.close()
                match_rooms.remove(r)

        if now - last_report > 10:
            total_relayed = default_room.relayed + sum(r.relayed for r in match_rooms)
            if total_relayed:
                print("  relayed %d race packets (%d active match rooms)" % (
                    total_relayed, len(match_rooms)), flush=True)
                default_room.relayed = 0
                for r in match_rooms:
                    r.relayed = 0
            last_report = now


if __name__ == "__main__":
    main()
