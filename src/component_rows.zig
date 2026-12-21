const std = @import("std");

/// Ordered rows with caller-chosen u32 keys in fixed storage, plus membership
/// for each filter declared in Filters. Every public declaration of Filters
/// must be a pure `fn (*const Row) bool` that reads only its row. Rows change
/// only through these methods. Initialization evaluates each filter once per
/// row, then only insert and replace evaluate it for the changed row.
/// Answer any other question, such as a search query, by scanning `iterate`.
///
/// Positions are the current order, 0..len. Keys are unique among present
/// rows and may be reused once removed. The value holds no pointers, so a
/// model may copy and store it. A failed call changes nothing.
pub fn Rows(comptime Row: type, comptime capacity: usize, comptime Filters: type) type {
    if (capacity == 0) @compileError("Rows capacity must be positive");
    const names = std.meta.declarations(Filters);
    for (names) |name| if (@TypeOf(@field(Filters, name)) != fn (*const Row) bool)
        @compileError("Rows filter '" ++ name ++ "' must be fn (*const Row) bool");

    return struct {
        const Self = @This();
        pub const Filter = std.meta.DeclEnum(Filters);
        pub const Entry = struct { key: u32, row: Row };
        pub const Item = struct { position: usize, key: u32, row: *const Row };
        pub const Error = error{ Full, DuplicateKey, OutOfBounds };
        const Slot = std.math.ByteAlignedInt(std.math.IntFittingRange(0, capacity));
        const Bits = [(capacity + 63) / 64]u64;

        // Rows stay in their slot, dense in 0..len, so reordering moves only
        // keys, slot numbers and bits. Bits past len are always zero.
        rows: [capacity]Row = undefined,
        keys: [capacity]u32 = undefined,
        slots: [capacity]Slot = undefined,
        members: [names.len]Bits = @splat(@splat(0)),
        len: usize = 0,

        pub fn init(entries: []const Entry) Error!Self {
            var self: Self = .{};
            // Insert checks Full before inspecting the first excess key.
            const keys = self.keys[0..@min(entries.len, capacity)];
            var ascending = true;
            var descending = true;
            for (entries[0..keys.len], 0..) |*entry, i| {
                keys[i] = entry.key;
                if (i == 0) continue;
                const prev = keys[i - 1];
                if (prev == entry.key) return error.DuplicateKey;
                if (prev > entry.key) ascending = false else descending = false;
            }
            if (!ascending and !descending) {
                // Only the key storage is scratch. Rows retain input order.
                std.sort.heap(u32, keys, {}, std.sort.asc(u32));
                for (1..keys.len) |i| {
                    if (keys[i - 1] == keys[i]) return error.DuplicateKey;
                }
            }
            if (entries.len > capacity) return error.Full;

            self.len = entries.len;
            for (entries, 0..) |*entry, i| {
                self.keys[i] = entry.key;
                self.slots[i] = @intCast(i);
                self.rows[i] = entry.row;
                self.classify(i);
            }
            return self;
        }

        pub fn row(self: *const Self, position: usize) *const Row {
            return &self.rows[self.slots[position]];
        }

        pub fn key(self: *const Self, position: usize) u32 {
            return self.keys[position];
        }

        pub fn find(self: *const Self, wanted: u32) ?usize {
            return std.mem.findScalar(u32, self.keys[0..self.len], wanted);
        }

        pub fn append(self: *Self, new_key: u32, value: Row) Error!void {
            return self.insert(self.len, new_key, value);
        }

        pub fn insert(self: *Self, position: usize, new_key: u32, value: Row) Error!void {
            const n = self.len;
            if (position > n) return error.OutOfBounds;
            if (n == capacity) return error.Full;
            if (self.find(new_key) != null) return error.DuplicateKey;
            @memmove(self.keys[position + 1 .. n + 1], self.keys[position..n]);
            @memmove(self.slots[position + 1 .. n + 1], self.slots[position..n]);
            self.keys[position] = new_key;
            self.slots[position] = @intCast(n);
            self.rows[n] = value;
            for (&self.members) |*bits| open(bits, position, n);
            self.len = n + 1;
            self.classify(position);
        }

        pub fn replace(self: *Self, position: usize, value: Row) Error!void {
            if (position >= self.len) return error.OutOfBounds;
            self.rows[self.slots[position]] = value;
            self.classify(position);
        }

        pub fn remove(self: *Self, position: usize) Error!Entry {
            const n = self.len;
            if (position >= n) return error.OutOfBounds;
            const slot = self.slots[position];
            const removed: Entry = .{ .key = self.keys[position], .row = self.rows[slot] };
            for (&self.members) |*bits| close(bits, position, n);
            @memmove(self.keys[position .. n - 1], self.keys[position + 1 .. n]);
            @memmove(self.slots[position .. n - 1], self.slots[position + 1 .. n]);
            self.len = n - 1;
            const last: Slot = @intCast(n - 1);
            if (slot != last) {
                self.rows[slot] = self.rows[last];
                self.slots[std.mem.findScalar(Slot, self.slots[0 .. n - 1], last).?] = slot;
            }
            return removed;
        }

        pub fn swap(self: *Self, a: usize, b: usize) Error!void {
            if (a >= self.len or b >= self.len) return error.OutOfBounds;
            if (a == b) return;
            std.mem.swap(u32, &self.keys[a], &self.keys[b]);
            std.mem.swap(Slot, &self.slots[a], &self.slots[b]);
            for (&self.members) |*bits| {
                const was = has(bits, a);
                put(bits, a, has(bits, b));
                put(bits, b, was);
            }
        }

        /// Shifts the rows between so the row at from ends up at to.
        pub fn move(self: *Self, from: usize, to: usize) Error!void {
            const n = self.len;
            if (from >= n or to >= n) return error.OutOfBounds;
            if (from == to) return;
            const moved_key = self.keys[from];
            const moved_slot = self.slots[from];
            if (from < to) {
                @memmove(self.keys[from..to], self.keys[from + 1 .. to + 1]);
                @memmove(self.slots[from..to], self.slots[from + 1 .. to + 1]);
            } else {
                @memmove(self.keys[to + 1 .. from + 1], self.keys[to..from]);
                @memmove(self.slots[to + 1 .. from + 1], self.slots[to..from]);
            }
            self.keys[to] = moved_key;
            self.slots[to] = moved_slot;
            for (&self.members) |*bits| {
                const member = has(bits, from);
                close(bits, from, n);
                open(bits, to, n - 1);
                put(bits, to, member);
            }
        }

        pub fn clear(self: *Self) void {
            self.len = 0;
            self.members = @splat(@splat(0));
        }

        /// First position at or after start in filter, or in every row for null.
        pub fn next(self: *const Self, filter: ?Filter, start: usize) ?usize {
            if (start >= self.len) return null;
            const bits = self.bitsFor(filter) orelse return start;
            var i = start / 64;
            var word = bits[i] & ~(bit(start) - 1);
            while (word == 0) {
                i += 1;
                if (i * 64 >= self.len) return null;
                word = bits[i];
            }
            return i * 64 + @ctz(word);
        }

        /// Last position before end in filter, or in every row for null.
        pub fn previous(self: *const Self, filter: ?Filter, end: usize) ?usize {
            const stop = @min(end, self.len);
            if (stop == 0) return null;
            const last = stop - 1;
            const bits = self.bitsFor(filter) orelse return last;
            var i = last / 64;
            var word = bits[i] & (~@as(u64, 0) >> @truncate(63 - last % 64));
            while (word == 0) {
                if (i == 0) return null;
                i -= 1;
                word = bits[i];
            }
            return i * 64 + 63 - @clz(word);
        }

        pub fn count(self: *const Self, filter: ?Filter) usize {
            const bits = self.bitsFor(filter) orelse return self.len;
            var total: usize = 0;
            for (bits[0 .. (self.len + 63) / 64]) |word| total += @popCount(word);
            return total;
        }

        /// Borrows self until the iterator is dropped.
        pub fn iterate(self: *const Self, filter: ?Filter, start: usize) Iterator {
            return .{ .rows = self, .filter = filter, .position = start };
        }

        pub const Iterator = struct {
            rows: *const Self,
            filter: ?Filter,
            position: usize,

            pub fn next(self: *Iterator) ?Item {
                const position = self.rows.next(self.filter, self.position) orelse return null;
                self.position = position + 1;
                return .{ .position = position, .key = self.rows.keys[position], .row = self.rows.row(position) };
            }
        };

        fn bitsFor(self: *const Self, filter: ?Filter) ?*const Bits {
            if (names.len == 0) return null;
            return &self.members[@backingInt(filter orelse return null)];
        }

        fn classify(self: *Self, position: usize) void {
            const value = self.row(position);
            inline for (names, 0..) |name, i| put(&self.members[i], position, @field(Filters, name)(value));
        }

        fn bit(position: usize) u64 {
            return @as(u64, 1) << @truncate(position);
        }

        fn has(bits: *const Bits, position: usize) bool {
            return bits[position / 64] & bit(position) != 0;
        }

        fn put(bits: *Bits, position: usize, value: bool) void {
            const word = &bits[position / 64];
            if (value) word.* |= bit(position) else word.* &= ~bit(position);
        }

        // Inserts a clear bit at position among n bits.
        fn open(bits: *Bits, position: usize, n: usize) void {
            const first = position / 64;
            var i = n / 64;
            while (i > first) : (i -= 1) bits[i] = bits[i] << 1 | bits[i - 1] >> 63;
            const low = bit(position) - 1;
            bits[first] = (bits[first] & low) | ((bits[first] & ~low) << 1);
        }

        // Deletes the bit at position among n bits.
        fn close(bits: *Bits, position: usize, n: usize) void {
            const first = position / 64;
            const low = bit(position) - 1;
            bits[first] = (bits[first] & low) | ((bits[first] >> 1) & ~low);
            for (first + 1..(n + 63) / 64) |i| {
                bits[i - 1] |= bits[i] << 63;
                bits[i] >>= 1;
            }
        }
    };
}
