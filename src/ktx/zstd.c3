// Pure-C3 RFC 8878 Zstandard compressor and decompressor for KTX2
// supercompression (scheme 2). Zero native dependencies on every target.
module ktx::zstd;

import std::core::mem;

excuse COMPRESS_FAILED, DECOMPRESS_FAILED, SIZE_MISMATCH;

const uint ZSTD_MAGIC = 0xFD2FB528;
const uint ZSTD_SKIP_MAGIC_LOW = 0x184D2A50;
const uint ZSTD_SKIP_MAGIC_HIGH = 0x184D2A5F;
const sz MAX_BLOCK_SIZE = 128 * 1024;
const uint MAX_HUF_LOG = 11;
const uint MAX_FSE_LOG = 9;

// RFC 8878 §3.1.1.3.2.2 predefined FSE distributions.
const short[36] LL_DEFAULT_NORM = {
	4, 3, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 1, 1, 1,
	2, 2, 2, 2, 2, 2, 2, 2, 2, 3, 2, 1, 1, 1, 1, 1,
	-1, -1, -1, -1,
};
const uint LL_DEFAULT_LOG = 6;

const short[53] ML_DEFAULT_NORM = {
	1, 4, 3, 2, 2, 2, 2, 2, 2, 1, 1, 1, 1, 1, 1, 1,
	1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1,
	1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, -1, -1,
	-1, -1, -1, -1, -1,
};
const uint ML_DEFAULT_LOG = 6;

const short[29] OF_DEFAULT_NORM = {
	1, 1, 1, 1, 1, 1, 2, 2, 2, 1, 1, 1, 1, 1, 1, 1,
	1, 1, 1, 1, 1, 1, 1, 1, -1, -1, -1, -1, -1,
};
const uint OF_DEFAULT_LOG = 5;

// RFC 8878 §3.1.1.3.2.1.1 literals length and match length code tables.
const uint[36] LL_BASE = {
	0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15,
	16, 18, 20, 22, 24, 28, 32, 40, 48, 64, 128, 256, 512, 1024, 2048, 4096,
	8192, 16384, 32768, 65536,
};
const char[36] LL_BITS = {
	0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
	1, 1, 1, 1, 2, 2, 3, 3, 4, 6, 7, 8, 9, 10, 11, 12,
	13, 14, 15, 16,
};

const uint[53] ML_BASE = {
	3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18,
	19, 20, 21, 22, 23, 24, 25, 26, 27, 28, 29, 30, 31, 32, 33, 34,
	35, 37, 39, 41, 43, 47, 51, 59, 67, 83, 99, 131, 259, 515, 1027, 2051,
	4099, 8195, 16387, 32771, 65539,
};
const char[53] ML_BITS = {
	0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
	0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
	1, 1, 1, 1, 2, 2, 3, 3, 4, 4, 5, 7, 8, 9, 10, 11,
	12, 13, 14, 15, 16,
};

fn uint rd16_le(char[] b, sz off) @inline
{
	return (uint)b[off] | ((uint)b[off + 1] << 8);
}

fn uint rd24_le(char[] b, sz off) @inline
{
	return (uint)b[off] | ((uint)b[off + 1] << 8) | ((uint)b[off + 2] << 16);
}

fn uint rd32_le(char[] b, sz off) @inline
{
	return (uint)b[off] | ((uint)b[off + 1] << 8) | ((uint)b[off + 2] << 16) | ((uint)b[off + 3] << 24);
}

fn ulong rd64_le(char[] b, sz off) @inline
{
	return (ulong)rd32_le(b, off) | ((ulong)rd32_le(b, off + 4) << 32);
}

fn uint high_bit(uint v) @inline
{
	uint r = 0;
	while (v > 1)
	{
		v >>= 1;
		r++;
	}
	return r;
}

<*
 Compress `src` into a Zstandard frame at the given level (1..22; 3 matches the libktx default).

 @param [&inout] allocator : "Allocator for the compressed output buffer"
 @param [in] src : "Input bytes to compress"
 @param level : "Compression level (clamped to 1..22)"

 @return "Newly allocated slice containing the compressed frame"
 @return? COMPRESS_FAILED
*>
fn char[]? compress(Allocator allocator, char[] src, int level = 3)
{
	return compress_pure(allocator, src, level);
}

// Forward LSB-first bitstream reader (for FSE NCount headers).
struct FwdBits @local
{
	char[] data;
	sz byte_pos;
	ulong buf;
	int avail;
}

fn void FwdBits.init(&self, char[] data)
{
	self.data = data;
	self.byte_pos = 0;
	self.buf = 0;
	self.avail = 0;
}

fn void FwdBits.refill(&self)
{
	while (self.avail <= 56 && self.byte_pos < self.data.len)
	{
		self.buf |= (ulong)self.data[self.byte_pos++] << self.avail;
		self.avail += 8;
	}
}

fn uint FwdBits.peek(&self, uint n)
{
	self.refill();
	if (n == 0) return 0;
	return (uint)(self.buf & ((1UL << n) - 1));
}

fn void FwdBits.consume(&self, uint n)
{
	if (n == 0) return;
	self.buf >>= n;
	self.avail -= (int)n;
}

fn sz FwdBits.bytes_consumed(&self)
{
	sz unused_full_bytes = self.avail > 0 ? (sz)(self.avail >> 3) : 0;
	return self.byte_pos - unused_full_bytes;
}

// Reverse MSB-first bitstream reader (for Huffman and FSE sequence streams).
struct RevBits @local
{
	char[] data;
	sz next_byte;
	ulong buf;
	int avail;
	int over_bits;
}

fn bool RevBits.init(&self, char[] data)
{
	if (data.len == 0) return false;
	uint last = (uint)data[^1];
	if (last == 0) return false;
	int hi = (int)high_bit(last);
	self.data = data;
	self.next_byte = data.len - 1;
	self.over_bits = 0;
	if (hi > 0)
	{
		uint rem = last & ((1u << hi) - 1u);
		self.buf = (ulong)rem << (64 - hi);
		self.avail = hi;
	}
	else
	{
		self.buf = 0;
		self.avail = 0;
	}
	return true;
}

fn void RevBits.refill(&self)
{
	while (self.avail <= 56 && self.next_byte > 0)
	{
		self.buf |= (ulong)self.data[--self.next_byte] << (56 - self.avail);
		self.avail += 8;
	}
}

fn uint RevBits.peek(&self, uint n)
{
	if (n == 0) return 0;
	self.refill();
	return (uint)(self.buf >> (64 - n));
}

fn void RevBits.consume(&self, uint n)
{
	if (n == 0) return;
	if ((int)n > self.avail)
	{
		self.over_bits += (int)n - self.avail;
		self.buf = 0;
		self.avail = 0;
	}
	else
	{
		self.buf <<= n;
		self.avail -= (int)n;
	}
}

fn uint RevBits.read(&self, uint n)
{
	if (n == 0) return 0;
	self.refill();
	uint v = (uint)(self.buf >> (64 - n));
	self.consume(n);
	return v;
}

fn bool RevBits.is_eof(&self) @inline
{
	return self.next_byte == 0 && self.avail == 0;
}

fn bool RevBits.overflowed(&self) @inline
{
	return self.over_bits > 0;
}

struct FseEntry @local
{
	ushort baseline;
	char nb_bits;
	char sym;
}

struct FseTable @local
{
	FseEntry[1 << MAX_FSE_LOG] entries;
	uint table_log;
	uint size;
	bool valid;
}

fn bool FseTable.build_rle(&self, char sym)
{
	self.table_log = 0;
	self.size = 1;
	self.entries[0] = { .baseline = 0, .nb_bits = 0, .sym = sym };
	self.valid = true;
	return true;
}

fn bool FseTable.build(&self, short[] norm, uint max_sym, uint table_log)
{
	if (table_log > MAX_FSE_LOG) return false;
	uint sz_t = 1u << table_log;
	uint mask = sz_t - 1u;
	uint step = (sz_t >> 1) + (sz_t >> 3) + 3u;
	uint high_thresh = sz_t - 1u;

	char[1 << MAX_FSE_LOG] table_sym;
	uint[256] symbol_next;
	if (max_sym >= 256) return false;

	for (uint s = 0; s <= max_sym; s++)
	{
		if (s >= (uint)norm.len) break;
		if (norm[s] == -1)
		{
			table_sym[high_thresh--] = (char)s;
			symbol_next[s] = 1;
		}
		else if (norm[s] > 0)
		{
			symbol_next[s] = (uint)norm[s];
		}
	}

	uint pos = 0;
	for (uint s = 0; s <= max_sym; s++)
	{
		if (s >= (uint)norm.len) break;
		if (norm[s] <= 0) continue;
		for (int i = 0; i < norm[s]; i++)
		{
			table_sym[pos] = (char)s;
			pos = (pos + step) & mask;
			while (pos > high_thresh) pos = (pos + step) & mask;
		}
	}
	if (pos != 0) return false;

	for (uint u = 0; u < sz_t; u++)
	{
		char s = table_sym[u];
		uint next = symbol_next[s]++;
		uint nb_bits = table_log - high_bit(next);
		self.entries[u] = {
			.sym = s,
			.nb_bits = (char)nb_bits,
			.baseline = (ushort)((next << nb_bits) - sz_t),
		};
	}
	self.table_log = table_log;
	self.size = sz_t;
	self.valid = true;
	return true;
}

// Parse RFC 8878 §4.1.1 normalized FSE frequency header. Returns bytes consumed.
fn sz? read_fse_ncount(char[] src, short[] norm_out, uint max_sym, uint max_log, uint* out_log, uint* out_max_sym) @local
{
	if (src.len == 0) return DECOMPRESS_FAILED~;
	FwdBits br;
	br.init(src);

	uint accuracy_log = br.peek(4) + 5;
	br.consume(4);
	if (accuracy_log > max_log) return DECOMPRESS_FAILED~;

	int remaining = (1 << accuracy_log) + 1;
	int threshold = 1 << accuracy_log;
	uint nb_bits = accuracy_log + 1;
	uint charnum = 0;
	bool previous0 = false;

	for (sz i = 0; i < norm_out.len; i++) norm_out[i] = 0;

	while (remaining > 1 && charnum <= max_sym)
	{
		if (previous0)
		{
			uint repeats = 0;
			while (true)
			{
				uint r = br.peek(2);
				br.consume(2);
				repeats += r;
				if (r != 3) break;
			}
			charnum += repeats;
			if (charnum > max_sym + 1) return DECOMPRESS_FAILED~;
			previous0 = false;
			if (charnum > max_sym) break;
		}

		int max_val = 2 * threshold - 1 - remaining;
		uint val;
		uint low = br.peek(nb_bits - 1);
		if ((int)low < max_val)
		{
			val = low;
			br.consume(nb_bits - 1);
		}
		else
		{
			uint full = br.peek(nb_bits);
			val = full;
			if ((int)full >= threshold) val -= (uint)max_val;
			br.consume(nb_bits);
		}

		int count = (int)val - 1;
		remaining -= count < 0 ? -count : count;
		if (count == 0) previous0 = true;
		norm_out[charnum++] = (short)count;

		if (remaining < threshold)
		{
			if (remaining <= 1) break;
			nb_bits = high_bit((uint)remaining) + 1;
			threshold = 1 << (nb_bits - 1);
		}
	}

	if (remaining != 1) return DECOMPRESS_FAILED~;
	sz consumed = br.bytes_consumed();
	if (consumed > src.len) return DECOMPRESS_FAILED~;
	*out_log = accuracy_log;
	*out_max_sym = charnum > 0 ? charnum - 1 : 0;
	return consumed;
}

struct HufEntry @local
{
	char sym;
	char nbits;
}

struct HufTable @local
{
	HufEntry[1 << MAX_HUF_LOG] entries;
	uint max_bits;
	bool valid;
}

fn bool HufTable.build_from_weights(&self, char[] weights)
{
	if (weights.len == 0 || weights.len > 255) return false;
	uint[MAX_HUF_LOG + 2] rank_count;
	uint weight_sum = 0;
	for (sz s = 0; s < weights.len; s++)
	{
		uint w = (uint)weights[s];
		if (w > MAX_HUF_LOG) return false;
		rank_count[w]++;
		if (w > 0) weight_sum += 1u << (w - 1);
	}
	if (weight_sum == 0) return false;

	uint max_bits = high_bit(weight_sum) + 1;
	if (max_bits > MAX_HUF_LOG) return false;
	uint total_slots = 1u << max_bits;
	uint left_over = total_slots - weight_sum;
	if (left_over == 0 || (left_over & (left_over - 1)) != 0) return false;

	uint last_w = high_bit(left_over) + 1;
	if (last_w > max_bits) return false;
	rank_count[last_w]++;

	uint[MAX_HUF_LOG + 2] rank_start;
	uint cur = 0;
	for (uint w = 1; w <= max_bits; w++)
	{
		rank_start[w] = cur;
		cur += rank_count[w] << (w - 1);
	}
	if (cur != total_slots) return false;

	for (sz s = 0; s < weights.len; s++)
	{
		uint w = (uint)weights[s];
		if (w == 0) continue;
		uint span = 1u << (w - 1);
		char nb = (char)(max_bits + 1 - w);
		uint base = rank_start[w];
		for (uint j = 0; j < span; j++)
		{
			self.entries[base + j] = { .sym = (char)s, .nbits = nb };
		}
		rank_start[w] += span;
	}

	// Implicit final symbol takes the leftover power-of-two weight.
	uint span_last = 1u << (last_w - 1);
	char nb_last = (char)(max_bits + 1 - last_w);
	uint base_last = rank_start[last_w];
	for (uint j = 0; j < span_last; j++)
	{
		self.entries[base_last + j] = { .sym = (char)weights.len, .nbits = nb_last };
	}

	self.max_bits = max_bits;
	self.valid = true;
	return true;
}

fn sz? read_huf_table(char[] src, HufTable* table) @local
{
	if (src.len == 0) return DECOMPRESS_FAILED~;
	uint h = (uint)src[0];
	sz pos = 1;
	char[256] weights;
	sz num_weights = 0;

	if (h >= 128)
	{
		num_weights = (sz)(h - 127);
		sz packed_bytes = (num_weights + 1) / 2;
		if (pos + packed_bytes > src.len) return DECOMPRESS_FAILED~;
		for (sz i = 0; i < packed_bytes; i++)
		{
			weights[i * 2] = (char)(src[pos + i] >> 4);
			if (i * 2 + 1 < num_weights)
			{
				weights[i * 2 + 1] = (char)(src[pos + i] & 0x0F);
			}
		}
		pos += packed_bytes;
	}
	else
	{
		sz comp_sz = (sz)h;
		if (pos + comp_sz > src.len) return DECOMPRESS_FAILED~;
		char[] fse_src = src[pos:comp_sz];
		pos += comp_sz;

		short[13] norm;
		uint fse_log = 0;
		uint fse_max_sym = 0;
		sz hdr = read_fse_ncount(fse_src, norm[..], 12, 6, &fse_log, &fse_max_sym)!;
		FseTable ft;
		if (!ft.build(norm[..], fse_max_sym, fse_log)) return DECOMPRESS_FAILED~;

		RevBits br;
		if (!br.init(fse_src[hdr..])) return DECOMPRESS_FAILED~;
		uint s1 = br.read(fse_log);
		uint s2 = br.read(fse_log);
		uint mask = ft.size - 1;

		while (true)
		{
			if (num_weights >= 255) return DECOMPRESS_FAILED~;
			FseEntry e1 = ft.entries[s1 & mask];
			weights[num_weights++] = e1.sym;
			s1 = (uint)e1.baseline + br.read((uint)e1.nb_bits);
			if (br.overflowed())
			{
				if (num_weights >= 255) return DECOMPRESS_FAILED~;
				weights[num_weights++] = ft.entries[s2 & mask].sym;
				break;
			}

			if (num_weights >= 255) return DECOMPRESS_FAILED~;
			FseEntry e2 = ft.entries[s2 & mask];
			weights[num_weights++] = e2.sym;
			s2 = (uint)e2.baseline + br.read((uint)e2.nb_bits);
			if (br.overflowed())
			{
				if (num_weights >= 255) return DECOMPRESS_FAILED~;
				weights[num_weights++] = ft.entries[s1 & mask].sym;
				break;
			}
		}
	}

	if (!table.build_from_weights(weights[:num_weights])) return DECOMPRESS_FAILED~;
	return pos;
}

fn void? decode_huf_stream(char[] src, char[] dst, HufTable* table) @local
{
	RevBits br;
	if (!br.init(src)) return DECOMPRESS_FAILED~;
	uint mb = table.max_bits;
	uint mask = (1u << mb) - 1u;
	for (sz i = 0; i < dst.len; i++)
	{
		uint code = br.peek(mb) & mask;
		HufEntry e = table.entries[code];
		dst[i] = e.sym;
		br.consume((uint)e.nbits);
	}
	if (!br.is_eof() || br.over_bits > (int)mb) return DECOMPRESS_FAILED~;
}

struct ZstdState @local
{
	HufTable* huf;
	FseTable* ll;
	FseTable* of;
	FseTable* ml;
	uint[3] rep;
}

fn sz? load_seq_fse(char[] src, uint mode, short[] def_norm, uint def_log, uint max_sym, uint max_log, FseTable* dst) @local
{
	switch (mode)
	{
		case 0:
			if (!dst.build(def_norm, max_sym, def_log)) return DECOMPRESS_FAILED~;
			return 0;
		case 1:
			if (src.len < 1) return DECOMPRESS_FAILED~;
			dst.build_rle(src[0]);
			return 1;
		case 2:
			short[64] norm;
			uint log = 0;
			uint actual_max = 0;
			sz hdr = read_fse_ncount(src, norm[..], max_sym, max_log, &log, &actual_max)!;
			if (!dst.build(norm[..], actual_max, log)) return DECOMPRESS_FAILED~;
			return hdr;
		case 3:
			if (!dst.valid) return DECOMPRESS_FAILED~;
			return 0;
		default:
			return DECOMPRESS_FAILED~;
	}
}

fn void? decode_compressed_block(char[] blk, char[] out, sz* out_pos, ZstdState* st, char[] lit_buf) @local
{
	if (blk.len == 0) return DECOMPRESS_FAILED~;
	sz p = 0;
	uint lhdr = (uint)blk[0];
	uint lit_type = lhdr & 3u;
	uint size_fmt = (lhdr >> 2) & 3u;

	sz regen_size = 0;
	sz comp_size = 0;
	int num_streams = 1;

	switch (lit_type)
	{
		case 0:
		case 1:
			if (size_fmt == 0 || size_fmt == 2)
			{
				regen_size = (sz)(lhdr >> 3);
				p = 1;
			}
			else if (size_fmt == 1)
			{
				if (blk.len < 2) return DECOMPRESS_FAILED~;
				regen_size = (sz)(rd16_le(blk, 0) >> 4);
				p = 2;
			}
			else
			{
				if (blk.len < 3) return DECOMPRESS_FAILED~;
				regen_size = (sz)(rd24_le(blk, 0) >> 4);
				p = 3;
			}
		case 2:
		case 3:
			if (size_fmt == 0 || size_fmt == 1)
			{
				if (blk.len < 3) return DECOMPRESS_FAILED~;
				uint v = rd24_le(blk, 0) >> 4;
				regen_size = (sz)(v & 0x3FFu);
				comp_size = (sz)((v >> 10) & 0x3FFu);
				num_streams = size_fmt == 0 ? 1 : 4;
				p = 3;
			}
			else if (size_fmt == 2)
			{
				if (blk.len < 4) return DECOMPRESS_FAILED~;
				uint v = rd32_le(blk, 0) >> 4;
				regen_size = (sz)(v & 0x3FFFu);
				comp_size = (sz)((v >> 14) & 0x3FFFu);
				num_streams = 4;
				p = 4;
			}
			else
			{
				if (blk.len < 5) return DECOMPRESS_FAILED~;
				ulong v = (rd64_le(blk, 0) & 0xFFFFFFFFFFUL) >> 4;
				regen_size = (sz)(v & 0x3FFFFUL);
				comp_size = (sz)((v >> 18) & 0x3FFFFUL);
				num_streams = 4;
				p = 5;
			}
		default:
			return DECOMPRESS_FAILED~;
	}

	if (regen_size > lit_buf.len) return DECOMPRESS_FAILED~;
	char[] lits = lit_buf[:regen_size];

	if (lit_type == 0)
	{
		if (p + regen_size > blk.len) return DECOMPRESS_FAILED~;
		if (regen_size > 0) mem::copy(lits.ptr, blk.ptr + p, regen_size);
		p += regen_size;
	}
	else if (lit_type == 1)
	{
		if (p + 1 > blk.len) return DECOMPRESS_FAILED~;
		char fill = blk[p++];
		for (sz i = 0; i < regen_size; i++) lits[i] = fill;
	}
	else
	{
		if (p + comp_size > blk.len) return DECOMPRESS_FAILED~;
		char[] lit_data = blk[p:comp_size];
		p += comp_size;

		sz stream_off = 0;
		if (lit_type == 2)
		{
			stream_off = read_huf_table(lit_data, st.huf)!;
		}
		else if (!st.huf.valid)
		{
			return DECOMPRESS_FAILED~;
		}

		char[] streams = lit_data[stream_off..];
		if (num_streams == 1)
		{
			decode_huf_stream(streams, lits, st.huf)!;
		}
		else
		{
			if (streams.len < 6) return DECOMPRESS_FAILED~;
			sz l1 = (sz)rd16_le(streams, 0);
			sz l2 = (sz)rd16_le(streams, 2);
			sz l3 = (sz)rd16_le(streams, 4);
			sz rem = streams.len - 6;
			if (l1 + l2 + l3 > rem) return DECOMPRESS_FAILED~;
			sz l4 = rem - l1 - l2 - l3;

			sz chunk = (regen_size + 3) / 4;
			if (chunk * 3 > regen_size) return DECOMPRESS_FAILED~;
			sz o = 6;
			decode_huf_stream(streams[o:l1], lits[0:chunk], st.huf)!; o += l1;
			decode_huf_stream(streams[o:l2], lits[chunk:chunk], st.huf)!; o += l2;
			decode_huf_stream(streams[o:l3], lits[chunk * 2:chunk], st.huf)!; o += l3;
			decode_huf_stream(streams[o:l4], lits[chunk * 3..], st.huf)!;
		}
	}

	if (p >= blk.len) return DECOMPRESS_FAILED~;
	uint b0 = (uint)blk[p++];
	uint num_seq = 0;
	if (b0 == 0)
	{
		if (*out_pos + lits.len > out.len) return SIZE_MISMATCH~;
		if (lits.len > 0) mem::copy(out.ptr + *out_pos, lits.ptr, lits.len);
		*out_pos += lits.len;
		return;
	}
	else if (b0 < 128)
	{
		num_seq = b0;
	}
	else if (b0 < 255)
	{
		if (p >= blk.len) return DECOMPRESS_FAILED~;
		num_seq = ((b0 - 128u) << 8) + (uint)blk[p++];
	}
	else
	{
		if (p + 2 > blk.len) return DECOMPRESS_FAILED~;
		num_seq = rd16_le(blk, p) + 0x7F00u;
		p += 2;
	}

	if (p >= blk.len) return DECOMPRESS_FAILED~;
	uint modes = (uint)blk[p++];
	if ((modes & 3u) != 0) return DECOMPRESS_FAILED~;

	uint ll_mode = (modes >> 6) & 3u;
	uint of_mode = (modes >> 4) & 3u;
	uint ml_mode = (modes >> 2) & 3u;

	short[] ll_def = LL_DEFAULT_NORM[..];
	short[] of_def = OF_DEFAULT_NORM[..];
	short[] ml_def = ML_DEFAULT_NORM[..];

	p += load_seq_fse(blk[p..], ll_mode, ll_def, LL_DEFAULT_LOG, 35, 9, st.ll)!;
	p += load_seq_fse(blk[p..], of_mode, of_def, OF_DEFAULT_LOG, 31, 8, st.of)!;
	p += load_seq_fse(blk[p..], ml_mode, ml_def, ML_DEFAULT_LOG, 52, 9, st.ml)!;

	RevBits br;
	if (!br.init(blk[p..])) return DECOMPRESS_FAILED~;

	uint ll_state = br.read(st.ll.table_log);
	uint of_state = br.read(st.of.table_log);
	uint ml_state = br.read(st.ml.table_log);
	uint ll_mask = st.ll.size - 1u;
	uint of_mask = st.of.size - 1u;
	uint ml_mask = st.ml.size - 1u;

	sz lit_pos = 0;
	for (uint i = 0; i < num_seq; i++)
	{
		FseEntry of_e = st.of.entries[of_state & of_mask];
		FseEntry ml_e = st.ml.entries[ml_state & ml_mask];
		FseEntry ll_e = st.ll.entries[ll_state & ll_mask];

		uint of_code = (uint)of_e.sym;
		uint ml_code = (uint)ml_e.sym;
		uint ll_code = (uint)ll_e.sym;
		if (ll_code >= 36 || ml_code >= 53 || of_code > 31) return DECOMPRESS_FAILED~;

		uint offset_val = (1u << of_code) + br.read(of_code);
		uint match_len = ML_BASE[ml_code] + br.read((uint)ML_BITS[ml_code]);
		uint lit_len = LL_BASE[ll_code] + br.read((uint)LL_BITS[ll_code]);

		if (i + 1 < num_seq)
		{
			ll_state = (uint)ll_e.baseline + br.read((uint)ll_e.nb_bits);
			ml_state = (uint)ml_e.baseline + br.read((uint)ml_e.nb_bits);
			of_state = (uint)of_e.baseline + br.read((uint)of_e.nb_bits);
		}
		if (br.overflowed()) return DECOMPRESS_FAILED~;

		uint offset = 0;
		if (offset_val > 3)
		{
			offset = offset_val - 3u;
			st.rep[2] = st.rep[1];
			st.rep[1] = st.rep[0];
			st.rep[0] = offset;
		}
		else
		{
			uint idx = lit_len == 0 ? offset_val : offset_val - 1u;
			switch (idx)
			{
				case 0:
					offset = st.rep[0];
				case 1:
					offset = st.rep[1];
					st.rep[1] = st.rep[0];
					st.rep[0] = offset;
				case 2:
					offset = st.rep[2];
					st.rep[2] = st.rep[1];
					st.rep[1] = st.rep[0];
					st.rep[0] = offset;
				case 3:
					if (st.rep[0] <= 1) return DECOMPRESS_FAILED~;
					offset = st.rep[0] - 1u;
					st.rep[2] = st.rep[1];
					st.rep[1] = st.rep[0];
					st.rep[0] = offset;
				default:
					return DECOMPRESS_FAILED~;
			}
		}

		if (lit_pos + (sz)lit_len > lits.len) return DECOMPRESS_FAILED~;
		if (*out_pos + (sz)lit_len + (sz)match_len > out.len) return SIZE_MISMATCH~;
		if (lit_len > 0)
		{
			mem::copy(out.ptr + *out_pos, lits.ptr + lit_pos, (sz)lit_len);
			*out_pos += (sz)lit_len;
			lit_pos += (sz)lit_len;
		}
		if (offset == 0 || (sz)offset > *out_pos) return DECOMPRESS_FAILED~;
		for (uint m = 0; m < match_len; m++)
		{
			out[*out_pos] = out[*out_pos - (sz)offset];
			(*out_pos)++;
		}
	}

	sz rem_lits = lits.len - lit_pos;
	if (*out_pos + rem_lits > out.len) return SIZE_MISMATCH~;
	if (rem_lits > 0)
	{
		mem::copy(out.ptr + *out_pos, lits.ptr + lit_pos, rem_lits);
		*out_pos += rem_lits;
	}
}

<*
 Decompress one or more Zstandard frames into a buffer of exactly `uncompressed_size` bytes.

 @param [&inout] allocator : "Allocator for the output buffer"
 @param [in] src : "Zstandard frame bytes"
 @param uncompressed_size : "Expected decoded byte count"
 @require uncompressed_size >= 0 : "Uncompressed size must be non-negative"

 @return "Newly allocated slice containing the decompressed bytes"
 @return? DECOMPRESS_FAILED, SIZE_MISMATCH
*>
fn char[]? decompress(Allocator allocator, char[] src, sz uncompressed_size)
{
	char[] out;
	if (uncompressed_size > 0)
	{
		out = alloc::new_array(allocator, char, uncompressed_size);
	}
	bool ok = false;
	defer if (!ok && uncompressed_size > 0) alloc::free(allocator, out);

	@pool()
	{
		ZstdState st = {
			.huf = mem::tnew(HufTable),
			.ll = mem::tnew(FseTable),
			.of = mem::tnew(FseTable),
			.ml = mem::tnew(FseTable),
			.rep = { 1, 4, 8 },
		};
		char[] lit_buf = mem::talloc_array(char, MAX_BLOCK_SIZE);

		sz pos = 0;
		sz out_pos = 0;
		while (pos < src.len)
		{
			if (pos + 4 > src.len) return DECOMPRESS_FAILED~;
			uint magic = rd32_le(src, pos);
			pos += 4;
			if (magic >= ZSTD_SKIP_MAGIC_LOW && magic <= ZSTD_SKIP_MAGIC_HIGH)
			{
				if (pos + 4 > src.len) return DECOMPRESS_FAILED~;
				sz skip = (sz)rd32_le(src, pos);
				pos += 4;
				if (pos + skip > src.len) return DECOMPRESS_FAILED~;
				pos += skip;
				continue;
			}
			if (magic != ZSTD_MAGIC) return DECOMPRESS_FAILED~;
			if (pos >= src.len) return DECOMPRESS_FAILED~;

			uint fhd = (uint)src[pos++];
			uint fcs_flag = (fhd >> 6) & 3u;
			bool single_seg = ((fhd >> 5) & 1u) != 0;
			bool has_checksum = ((fhd >> 2) & 1u) != 0;
			uint dict_flag = fhd & 3u;
			if (((fhd >> 3) & 1u) != 0) return DECOMPRESS_FAILED~;

			if (!single_seg)
			{
				if (pos >= src.len) return DECOMPRESS_FAILED~;
				pos++; // window descriptor
			}
			sz dict_bytes = dict_flag == 3 ? 4 : (sz)dict_flag;
			if (pos + dict_bytes > src.len) return DECOMPRESS_FAILED~;
			pos += dict_bytes;

			sz fcs_bytes = 0;
			switch (fcs_flag)
			{
				case 0: fcs_bytes = single_seg ? 1 : 0;
				case 1: fcs_bytes = 2;
				case 2: fcs_bytes = 4;
				case 3: fcs_bytes = 8;
			}
			if (pos + fcs_bytes > src.len) return DECOMPRESS_FAILED~;
			pos += fcs_bytes;

			// Reset per-frame decoder state (repeat offsets & entropy tables).
			st.rep = { 1, 4, 8 };
			st.huf.valid = false;
			st.ll.valid = false;
			st.of.valid = false;
			st.ml.valid = false;

			while (true)
			{
				if (pos + 3 > src.len) return DECOMPRESS_FAILED~;
				uint bh = rd24_le(src, pos);
				pos += 3;
				bool last_blk = (bh & 1u) != 0;
				uint btype = (bh >> 1) & 3u;
				sz bsize = (sz)(bh >> 3);

				switch (btype)
				{
					case 0:
						if (pos + bsize > src.len) return DECOMPRESS_FAILED~;
						if (out_pos + bsize > out.len) return SIZE_MISMATCH~;
						if (bsize > 0) mem::copy(out.ptr + out_pos, src.ptr + pos, bsize);
						pos += bsize;
						out_pos += bsize;
					case 1:
						if (pos + 1 > src.len) return DECOMPRESS_FAILED~;
						char fill = src[pos++];
						if (out_pos + bsize > out.len) return SIZE_MISMATCH~;
						for (sz i = 0; i < bsize; i++) out[out_pos++] = fill;
					case 2:
						if (pos + bsize > src.len) return DECOMPRESS_FAILED~;
						decode_compressed_block(src[pos:bsize], out, &out_pos, &st, lit_buf)!;
						pos += bsize;
					default:
						return DECOMPRESS_FAILED~;
				}
				if (last_blk) break;
			}

			if (has_checksum)
			{
				if (pos + 4 > src.len) return DECOMPRESS_FAILED~;
				pos += 4;
			}
		}

		if (uncompressed_size == 0 && src.len == 0) return DECOMPRESS_FAILED~;
		if (out_pos != uncompressed_size) return SIZE_MISMATCH~;
	};

	ok = true;
	return out;
}
