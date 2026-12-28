// Pure-C3 RFC 8878 Zstandard compressor used on all targets.
module ktx::zstd;

import std::core::mem;

const sz WINDOW_SIZE @local = 1 << 20;
const uint WINDOW_DESC @local = 10 << 3; // 1 MB window
const uint HASH_PRIME @local = 0x9E3779B1u;
const uint MAX_SEQ_COUNT @local = 65536;

fn void wr16_le(char[] b, sz off, uint v) @local @inline
{
	b[off] = (char)(v & 0xFFu);
	b[off + 1] = (char)((v >> 8) & 0xFFu);
}

fn void wr24_le(char[] b, sz off, uint v) @local @inline
{
	b[off] = (char)(v & 0xFFu);
	b[off + 1] = (char)((v >> 8) & 0xFFu);
	b[off + 2] = (char)((v >> 16) & 0xFFu);
}

fn void wr32_le(char[] b, sz off, uint v) @local @inline
{
	b[off] = (char)(v & 0xFFu);
	b[off + 1] = (char)((v >> 8) & 0xFFu);
	b[off + 2] = (char)((v >> 16) & 0xFFu);
	b[off + 3] = (char)((v >> 24) & 0xFFu);
}

fn void wr64_le(char[] b, sz off, ulong v) @local @inline
{
	wr32_le(b, off, (uint)(v & 0xFFFFFFFFUL));
	wr32_le(b, off + 4, (uint)(v >> 32));
}

// LSB-first forward bitstream writer for FSE NCount headers.
struct FwdBitWriter @local
{
	char[] buf;
	sz pos;
	ulong bits;
	uint count;
	bool overflow;
}

fn void FwdBitWriter.init(&self, char[] buf)
{
	self.buf = buf;
	self.pos = 0;
	self.bits = 0;
	self.count = 0;
	self.overflow = false;
}

fn void FwdBitWriter.write(&self, uint val, uint nb)
{
	if (nb == 0) return;
	ulong mask = (1UL << nb) - 1UL;
	self.bits |= ((ulong)val & mask) << self.count;
	self.count += nb;
	while (self.count >= 8)
	{
		if (self.pos >= self.buf.len)
		{
			self.overflow = true;
			return;
		}
		self.buf[self.pos++] = (char)(self.bits & 0xFFUL);
		self.bits >>= 8;
		self.count -= 8;
	}
}

fn sz FwdBitWriter.finish(&self)
{
	if (self.count > 0)
	{
		if (self.pos >= self.buf.len)
		{
			self.overflow = true;
			return self.pos;
		}
		self.buf[self.pos++] = (char)(self.bits & 0xFFUL);
		self.bits = 0;
		self.count = 0;
	}
	return self.pos;
}

// Packs bits LSB-first with a trailing sentinel 1 bit so RevBits reads them back LIFO.
struct RevBitWriter @local
{
	char[] buf;
	sz pos;
	ulong bits;
	uint count;
	bool overflow;
}

fn void RevBitWriter.init(&self, char[] buf)
{
	self.buf = buf;
	self.pos = 0;
	self.bits = 0;
	self.count = 0;
	self.overflow = false;
}

fn void RevBitWriter.write(&self, uint val, uint nb)
{
	if (nb == 0) return;
	ulong mask = (1UL << nb) - 1UL;
	self.bits |= ((ulong)val & mask) << self.count;
	self.count += nb;
	while (self.count >= 8)
	{
		if (self.pos >= self.buf.len)
		{
			self.overflow = true;
			return;
		}
		self.buf[self.pos++] = (char)(self.bits & 0xFFUL);
		self.bits >>= 8;
		self.count -= 8;
	}
}

fn sz RevBitWriter.finish(&self)
{
	self.bits |= 1UL << self.count;
	self.count++;
	while (self.count > 0)
	{
		if (self.pos >= self.buf.len)
		{
			self.overflow = true;
			return self.pos;
		}
		self.buf[self.pos++] = (char)(self.bits & 0xFFUL);
		self.bits >>= 8;
		self.count = self.count >= 8 ? self.count - 8 : 0;
	}
	return self.pos;
}

struct FseSymEnc @local
{
	ushort cumul;
	ushort k;
	ushort thresh;
	char max_bits_out;
}

struct FseCTable @local
{
	ushort[1 << MAX_FSE_LOG] state_table;
	FseSymEnc[256] syms;
	uint table_log;
	uint size;
	bool rle;
}

fn void FseCTable.build_rle(&self, char sym)
{
	self.table_log = 0;
	self.size = 1;
	self.rle = true;
	self.state_table[0] = 0;
	self.syms[sym] = { .cumul = 0, .k = 1, .thresh = 0, .max_bits_out = 0 };
}

// Mirrors FseTable.build so every transition matches decoder state order exactly.
fn bool FseCTable.build(&self, short[] norm, uint max_sym, uint table_log)
{
	if (table_log == 0 || table_log > MAX_FSE_LOG || max_sym >= 256) return false;
	uint sz_t = 1u << table_log;
	uint mask = sz_t - 1u;
	uint step = (sz_t >> 1) + (sz_t >> 3) + 3u;
	uint high_thresh = sz_t - 1u;

	char[1 << MAX_FSE_LOG] table_sym;
	uint[256] symbol_next;
	ushort[256] sym_count;
	uint cumul = 0;
	for (uint s = 0; s <= max_sym; s++)
	{
		if (s >= (uint)norm.len) break;
		short n = norm[s];
		if (n == -1)
		{
			table_sym[high_thresh--] = (char)s;
			symbol_next[s] = 1;
			sym_count[s] = 1;
		}
		else if (n > 0)
		{
			symbol_next[s] = (uint)n;
			sym_count[s] = (ushort)n;
		}
		else
		{
			sym_count[s] = 0;
		}
		if (sym_count[s] > 0)
		{
			uint c = (uint)sym_count[s];
			uint max_b = table_log - high_bit(c);
			uint shift_val = c << max_b;
			uint thresh = shift_val > sz_t ? shift_val - sz_t : 0;
			self.syms[s] = {
				.cumul = (ushort)cumul,
				.k = (ushort)c,
				.thresh = (ushort)thresh,
				.max_bits_out = (char)max_b,
			};
			cumul += c;
		}
	}
	if (cumul != sz_t) return false;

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
		uint idx = (uint)self.syms[s].cumul + (next - (uint)self.syms[s].k);
		self.state_table[idx] = (ushort)u;
	}
	self.table_log = table_log;
	self.size = sz_t;
	self.rle = false;
	return true;
}

fn uint FseCTable.init_state(&self, char sym) @inline
{
	if (self.rle) return 0;
	return (uint)self.state_table[self.syms[sym].cumul];
}

fn void FseCTable.encode(&self, uint* state, char sym, RevBitWriter* bw) @inline
{
	if (self.rle) return;
	FseSymEnc se = self.syms[sym];
	uint st = *state;
	uint nb = st >= (uint)se.thresh ? (uint)se.max_bits_out : (uint)se.max_bits_out - 1u;
	bw.write(st, nb);
	uint next = (self.size + st) >> nb;
	*state = (uint)self.state_table[(uint)se.cumul + (next - (uint)se.k)];
}

fn bool normalize_counts(uint[] counts, uint total, uint max_sym, uint table_log, short[] norm_out, bool cap_half = false) @local
{
	if (total == 0 || table_log == 0 || table_log > MAX_FSE_LOG) return false;
	int table_size = 1 << table_log;
	for (sz i = 0; i < norm_out.len; i++) norm_out[i] = 0;

	uint active = 0;
	uint largest_sym = 0;
	uint largest_count = 0;
	for (uint s = 0; s <= max_sym; s++)
	{
		if (counts[s] == 0) continue;
		active++;
		if (counts[s] > largest_count)
		{
			largest_count = counts[s];
			largest_sym = s;
		}
	}
	if (active == 0 || (int)active > table_size) return false;
	if (cap_half && active < 2) return false;

	int remaining = table_size;
	for (uint s = 0; s <= max_sym; s++)
	{
		if (counts[s] == 0) continue;
		ulong scaled = (ulong)counts[s] * (ulong)table_size;
		if (scaled < (ulong)total)
		{
			norm_out[s] = -1;
			remaining -= 1;
		}
		else
		{
			int v = (int)(scaled / (ulong)total);
			if (v < 1) v = 1;
			norm_out[s] = (short)v;
			remaining -= v;
		}
	}

	if (remaining > 0)
	{
		if (norm_out[largest_sym] < 0)
		{
			norm_out[largest_sym] = (short)(1 + remaining);
		}
		else
		{
			norm_out[largest_sym] += (short)remaining;
		}
		remaining = 0;
	}
	else if (remaining < 0)
	{
		while (remaining < 0)
		{
			uint best = max_sym + 1;
			short best_n = 1;
			for (uint s = 0; s <= max_sym; s++)
			{
				if (norm_out[s] > best_n)
				{
					best_n = norm_out[s];
					best = s;
				}
			}
			if (best > max_sym) return false;
			norm_out[best]--;
			remaining++;
		}
	}

	if (cap_half)
	{
		// Keeping every symbol count <= table_size/2 ensures nb_bits >= 1 for all FSE states.
		int cap = table_size >> 1;
		for (uint s = 0; s <= max_sym; s++)
		{
			if (norm_out[s] <= cap) continue;
			int excess = (int)norm_out[s] - cap;
			norm_out[s] = (short)cap;
			while (excess > 0)
			{
				bool progressed = false;
				for (uint t = 0; t <= max_sym && excess > 0; t++)
				{
					if (t == s || counts[t] == 0) continue;
					if (norm_out[t] == -1)
					{
						norm_out[t] = 2;
						excess--;
						progressed = true;
					}
					else if (norm_out[t] > 0 && norm_out[t] < cap)
					{
						norm_out[t]++;
						excess--;
						progressed = true;
					}
				}
				if (!progressed) return false;
			}
		}
	}

	int check_sum = 0;
	for (uint s = 0; s <= max_sym; s++)
	{
		int n = (int)norm_out[s];
		check_sum += n < 0 ? -n : n;
	}
	return check_sum == table_size;
}

// Mirrors read_fse_ncount in zstd.c3 line-for-line.
fn sz? write_fse_ncount(char[] dst, short[] norm, uint max_sym, uint table_log) @local
{
	FwdBitWriter fw;
	fw.init(dst);
	fw.write(table_log - 5u, 4);

	int remaining = (1 << table_log) + 1;
	int threshold = 1 << table_log;
	uint nb_bits = table_log + 1u;
	uint charnum = 0;
	bool previous0 = false;

	while (remaining > 1 && charnum <= max_sym)
	{
		if (previous0)
		{
			uint zeros = 0;
			while (charnum + zeros <= max_sym && norm[charnum + zeros] == 0) zeros++;
			charnum += zeros;
			while (zeros >= 3)
			{
				fw.write(3, 2);
				zeros -= 3;
			}
			fw.write(zeros, 2);
			previous0 = false;
			if (charnum > max_sym) break;
		}

		int max_val = 2 * threshold - 1 - remaining;
		int count = (int)norm[charnum++];
		uint val = (uint)(count + 1);
		if ((int)val < max_val)
		{
			fw.write(val, nb_bits - 1u);
		}
		else if ((int)val < threshold)
		{
			fw.write(val, nb_bits);
		}
		else
		{
			fw.write(val + (uint)max_val, nb_bits);
		}

		remaining -= count < 0 ? -count : count;
		if (count == 0) previous0 = true;

		if (remaining < threshold)
		{
			if (remaining <= 1) break;
			nb_bits = high_bit((uint)remaining) + 1u;
			threshold = 1 << (nb_bits - 1u);
		}
	}

	if (remaining != 1) return COMPRESS_FAILED~;
	sz written = fw.finish();
	if (fw.overflow) return COMPRESS_FAILED~;
	return written;
}

fn uint pick_fse_log(uint total, uint active, uint max_log) @local
{
	uint min_log = 5;
	while ((1u << min_log) < active + 1u && min_log < max_log) min_log++;
	uint want = min_log;
	if (total >= 2048) { want = 9; }
	else if (total >= 512) { want = 8; }
	else if (total >= 128) { want = 7; }
	else if (total >= 32) { want = 6; }
	if (want < min_log) want = min_log;
	if (want > max_log) want = max_log;
	return want;
}

fn double estimate_entropy_bits(uint[] counts, uint total, short[] norm, uint table_log, uint max_sym) @local
{
	double bits = 0.0;
	double table_sz = (double)(1u << table_log);
	for (uint s = 0; s <= max_sym; s++)
	{
		if (counts[s] == 0) continue;
		if (s >= (uint)norm.len || norm[s] == 0) return 1e30;
		double prob = (double)(norm[s] < 0 ? 1 : norm[s]) / table_sz;
		double b = 0.0;
		double p = prob;
		while (p < 0.5)
		{
			p *= 2.0;
			b += 1.0;
		}
		b += (1.0 - p) * 1.442695;
		bits += (double)counts[s] * b;
	}
	return bits;
}

struct Seq @local
{
	uint ll_extra;
	uint ml_extra;
	uint of_extra;
	char ll_code;
	char of_code;
	char ml_code;
}

fn char encode_ll(uint lit_len, uint* extra) @local @inline
{
	if (lit_len < 16)
	{
		*extra = 0;
		return (char)lit_len;
	}
	for (uint c = 35; c >= 16; c--)
	{
		if (lit_len >= LL_BASE[c])
		{
			*extra = lit_len - LL_BASE[c];
			return (char)c;
		}
	}
	*extra = 0;
	return 0;
}

fn char encode_ml(uint match_len, uint* extra) @local @inline
{
	if (match_len < 35)
	{
		*extra = 0;
		return (char)(match_len - 3u);
	}
	for (uint c = 52; c >= 32; c--)
	{
		if (match_len >= ML_BASE[c])
		{
			*extra = match_len - ML_BASE[c];
			return (char)c;
		}
	}
	*extra = 0;
	return 0;
}

fn char encode_of(uint offset_val, uint* extra) @local @inline
{
	uint code = high_bit(offset_val);
	*extra = offset_val - (1u << code);
	return (char)code;
}

fn uint hash4(char[] data, sz pos, uint shift) @local @inline
{
	return (rd32_le(data, pos) * HASH_PRIME) >> shift;
}

fn uint match_length(char[] src, sz a, sz b, sz limit) @local @inline
{
	sz max_len = limit - b;
	if (max_len > 65539 + 65535) max_len = 65539 + 65535;
	sz n = 0;
	while (n + 8 <= max_len && rd64_le(src, a + n) == rd64_le(src, b + n)) n += 8;
	while (n < max_len && src[a + n] == src[b + n]) n++;
	return (uint)n;
}

struct MatchCand @local
{
	uint len;
	uint offset;
}

fn MatchCand find_best_match(char[] src, sz pos, sz blk_end, sz min_pos, int[] head, int[] chain, uint hash_shift, uint chain_mask, uint max_probes, uint min_match, uint[3] rep) @local
{
	MatchCand best = { .len = 0, .offset = 0 };
	if (pos + 4 > blk_end) return best;

	// Check repeat offsets first (allowed down to length 3).
	for (uint r = 0; r < 3; r++)
	{
		uint off = rep[r];
		if (off == 0 || (sz)off > pos - min_pos) continue;
		uint mlen = match_length(src, pos - (sz)off, pos, blk_end);
		if (mlen >= 3 && mlen > best.len)
		{
			best = { .len = mlen, .offset = off };
		}
	}

	uint h = hash4(src, pos, hash_shift);
	int cand = head[h];
	uint cur_min = best.len >= min_match ? best.len + 1u : min_match;
	uint probes = 0;
	sz max_chain_dist = (sz)chain_mask + 1;
	while (cand >= 0 && (sz)cand >= min_pos && probes < max_probes)
	{
		sz dist = pos - (sz)cand;
		if (dist <= 0 || dist > WINDOW_SIZE) break;
		if (chain.len > 0 && dist >= max_chain_dist) break;
		if (src[(sz)cand] == src[pos] && rd32_le(src, (sz)cand) == rd32_le(src, pos))
		{
			uint mlen = match_length(src, (sz)cand, pos, blk_end);
			if (mlen >= cur_min)
			{
				best = { .len = mlen, .offset = (uint)dist };
				cur_min = mlen + 1u;
				if (mlen >= 128) break;
			}
		}
		if (chain.len == 0) break;
		int prev = chain[(sz)cand & (sz)chain_mask];
		if (prev >= cand) break;
		cand = prev;
		probes++;
	}
	return best;
}

fn void insert_pos(char[] src, sz pos, sz limit, int[] head, int[] chain, uint hash_shift, uint chain_mask) @local @inline
{
	if (pos + 4 > limit) return;
	uint h = hash4(src, pos, hash_shift);
	int prev = head[h];
	if (chain.len > 0) chain[pos & (sz)chain_mask] = prev;
	head[h] = (int)pos;
}

struct HufNode @local
{
	uint freq;
	int parent;
	int left;
	int right;
	bool used;
}

fn uint build_huf_lengths(uint[256]* freqs, char[256]* nbits_out, uint* max_sym_out) @local
{
	HufNode[512] nodes;
	int[256] sym_node;
	uint active = 0;
	uint max_sym = 0;

	for (uint s = 0; s < 256; s++)
	{
		(*nbits_out)[s] = 0;
		sym_node[s] = -1;
		if ((*freqs)[s] == 0) continue;
		nodes[active] = { .freq = (*freqs)[s], .parent = -1, .left = -1, .right = -1, .used = false };
		sym_node[s] = (int)active;
		active++;
		max_sym = s;
	}
	*max_sym_out = max_sym;
	if (active < 2) return 0;

	uint num_nodes = active;
	while (true)
	{
		int a = -1;
		int b = -1;
		for (uint i = 0; i < num_nodes; i++)
		{
			if (nodes[i].used) continue;
			if (a < 0 || nodes[i].freq < nodes[a].freq)
			{
				b = a;
				a = (int)i;
			}
			else if (b < 0 || nodes[i].freq < nodes[b].freq)
			{
				b = (int)i;
			}
		}
		if (b < 0) break;
		nodes[a].used = true;
		nodes[b].used = true;
		nodes[a].parent = (int)num_nodes;
		nodes[b].parent = (int)num_nodes;
		nodes[num_nodes] = {
			.freq = nodes[a].freq + nodes[b].freq,
			.parent = -1,
			.left = a,
			.right = b,
			.used = false,
		};
		num_nodes++;
	}

	uint max_len = 0;
	for (uint s = 0; s < 256; s++)
	{
		if (sym_node[s] < 0) continue;
		uint depth = 0;
		int cur = sym_node[s];
		while (nodes[cur].parent >= 0)
		{
			depth++;
			cur = nodes[cur].parent;
		}
		if (depth > MAX_HUF_LOG) depth = MAX_HUF_LOG;
		(*nbits_out)[s] = (char)depth;
		if (depth > max_len) max_len = depth;
	}

	// Rebalance Kraft sum to 2^MAX_HUF_LOG whenever lengths were clamped.
	uint target = 1u << MAX_HUF_LOG;
	uint kraft = 0;
	for (uint s = 0; s < 256; s++)
	{
		if ((*nbits_out)[s] > 0) kraft += 1u << (MAX_HUF_LOG - (uint)(*nbits_out)[s]);
	}
	while (kraft > target)
	{
		int pick = -1;
		for (uint s = 0; s < 256; s++)
		{
			uint nb = (uint)(*nbits_out)[s];
			if (nb == 0 || nb >= MAX_HUF_LOG) continue;
			if (pick < 0 || nb > (uint)(*nbits_out)[pick] || (nb == (uint)(*nbits_out)[pick] && (*freqs)[s] < (*freqs)[pick]))
			{
				pick = (int)s;
			}
		}
		if (pick < 0) return 0;
		uint nb = (uint)(*nbits_out)[pick];
		kraft -= 1u << (MAX_HUF_LOG - nb - 1u);
		(*nbits_out)[pick] = (char)(nb + 1u);
	}
	while (kraft < target)
	{
		uint gap = target - kraft;
		int pick = -1;
		for (uint s = 0; s < 256; s++)
		{
			uint nb = (uint)(*nbits_out)[s];
			if (nb <= 1) continue;
			uint delta = 1u << (MAX_HUF_LOG - nb);
			if (delta <= gap)
			{
				if (pick < 0 || (*freqs)[s] > (*freqs)[pick]) pick = (int)s;
			}
		}
		if (pick < 0) return 0;
		uint nb = (uint)(*nbits_out)[pick];
		kraft += 1u << (MAX_HUF_LOG - nb);
		(*nbits_out)[pick] = (char)(nb - 1u);
	}

	max_len = 0;
	for (uint s = 0; s < 256; s++)
	{
		if ((uint)(*nbits_out)[s] > max_len) max_len = (uint)(*nbits_out)[s];
	}
	return max_len;
}

fn sz encode_huf_stream(char[] src, char[] dst, ushort[256]* codes, char[256]* nbits) @local
{
	RevBitWriter bw;
	bw.init(dst);
	for (sz i = src.len; i > 0; i--)
	{
		char s = src[i - 1];
		bw.write((uint)(*codes)[s], (uint)(*nbits)[s]);
	}
	sz written = bw.finish();
	if (bw.overflow) return 0;
	return written;
}

fn sz encode_huf_weights_fse(char[] weights, char[] dst) @local
{
	if (weights.len < 2 || weights.len > 255) return 0;
	uint[13] counts;
	uint max_w = 0;
	uint active = 0;
	for (sz i = 0; i < weights.len; i++)
	{
		uint w = (uint)weights[i];
		if (w > 12) return 0;
		if (counts[w] == 0) active++;
		counts[w]++;
		if (w > max_w) max_w = w;
	}
	if (active < 2) return 0;

	uint fse_log = 6;
	short[13] norm;
	if (!normalize_counts(counts[..], (uint)weights.len, max_w, fse_log, norm[..], true)) return 0;

	FseCTable ct;
	if (!ct.build(norm[..], max_w, fse_log)) return 0;

	sz hdr = write_fse_ncount(dst, norm[..], max_w, fse_log) ?? 0;
	if (hdr == 0 || hdr >= 128) return 0;

	RevBitWriter bw;
	bw.init(dst[hdr..]);
	sz n = weights.len;
	uint s1;
	uint s2;
	if ((n & 1) == 0)
	{
		s1 = ct.init_state(weights[n - 2]);
		s2 = ct.init_state(weights[n - 1]);
	}
	else
	{
		s2 = ct.init_state(weights[n - 2]);
		s1 = ct.init_state(weights[n - 1]);
	}
	for (sz i = n - 2; i > 0; i--)
	{
		sz idx = i - 1;
		if ((idx & 1) == 0)
		{
			ct.encode(&s1, weights[idx], &bw);
		}
		else
		{
			ct.encode(&s2, weights[idx], &bw);
		}
	}
	bw.write(s2, fse_log);
	bw.write(s1, fse_log);
	sz stream_len = bw.finish();
	if (bw.overflow) return 0;
	sz total = hdr + stream_len;
	if (total >= 128) return 0;
	return total;
}

fn sz encode_literals(char[] lits, char[] dst) @local
{
	sz n = lits.len;
	// Raw header helper size.
	sz raw_hdr = n <= 31 ? 1 : (n <= 4095 ? 2 : 3);
	sz raw_total = raw_hdr + n;

	// Check RLE literals first.
	if (n >= 3)
	{
		char b0 = lits[0];
		bool all_eq = true;
		for (sz i = 1; i < n; i++)
		{
			if (lits[i] != b0)
			{
				all_eq = false;
				break;
			}
		}
		if (all_eq)
		{
			if (n <= 31)
			{
				dst[0] = (char)(((uint)n << 3) | 1u);
				dst[1] = b0;
				return 2;
			}
			else if (n <= 4095)
			{
				wr16_le(dst, 0, ((uint)n << 4) | (1u << 2) | 1u);
				dst[2] = b0;
				return 3;
			}
			else
			{
				wr24_le(dst, 0, ((uint)n << 4) | (3u << 2) | 1u);
				dst[3] = b0;
				return 4;
			}
		}
	}

	// Attempt Huffman-compressed literals (lit_type = 2).
	if (n >= 64)
	{
		uint[256] freqs;
		for (sz i = 0; i < n; i++) freqs[lits[i]]++;
		char[256] nbits;
		uint max_sym = 0;
		uint max_bits = build_huf_lengths(&freqs, &nbits, &max_sym);
		if (max_bits > 0 && max_sym > 0)
		{
			char[256] weights;
			uint[MAX_HUF_LOG + 2] rank_count;
			for (uint s = 0; s <= max_sym; s++)
			{
				if (nbits[s] > 0)
				{
					uint w = max_bits + 1u - (uint)nbits[s];
					weights[s] = (char)w;
					rank_count[w]++;
				}
			}
			uint[MAX_HUF_LOG + 2] rank_start;
			uint cur = 0;
			for (uint w = 1; w <= max_bits; w++)
			{
				rank_start[w] = cur;
				cur += rank_count[w] << (w - 1u);
			}
			ushort[256] codes;
			for (uint s = 0; s <= max_sym; s++)
			{
				uint w = (uint)weights[s];
				if (w == 0) continue;
				codes[s] = (ushort)(rank_start[w] >> (w - 1u));
				rank_start[w] += 1u << (w - 1u);
			}

			bool four_streams = n >= 1024;
			sz max_hdr = n <= 1023 ? 3 : (n <= 16383 ? 4 : 5);
			char[] lit_body = dst[max_hdr..];
			if (lit_body.len > 4)
			{
				sz hdr_bytes = 0;
				sz num_w = (sz)max_sym; // implicit final symbol
				char[128] fse_buf;
				sz fse_len = encode_huf_weights_fse(weights[:num_w], fse_buf[..]);
				sz direct_len = num_w <= 128 ? 1 + (num_w + 1) / 2 : 9999;

				if (fse_len > 0 && 1 + fse_len < direct_len)
				{
					if (1 + fse_len <= lit_body.len)
					{
						lit_body[0] = (char)fse_len;
						mem::copy(lit_body.ptr + 1, &fse_buf[0], fse_len);
						hdr_bytes = 1 + fse_len;
					}
				}
				else if (num_w <= 128 && direct_len <= lit_body.len)
				{
					lit_body[0] = (char)(127 + num_w);
					sz packed = (num_w + 1) / 2;
					for (sz i = 0; i < packed; i++)
					{
						char hi = weights[i * 2];
						char lo = (i * 2 + 1 < num_w) ? weights[i * 2 + 1] : 0;
						lit_body[1 + i] = (char)((hi << 4) | lo);
					}
					hdr_bytes = direct_len;
				}

				if (hdr_bytes > 0)
				{
					sz stream_bytes = 0;
					char[] sbuf = lit_body[hdr_bytes..];
					if (!four_streams)
					{
						stream_bytes = encode_huf_stream(lits, sbuf, &codes, &nbits);
					}
					else if (sbuf.len > 6)
					{
						sz chunk = (n + 3) / 4;
						sz o = 6;
						sz l1 = encode_huf_stream(lits[0:chunk], sbuf[o..], &codes, &nbits); o += l1;
						sz l2 = l1 > 0 ? encode_huf_stream(lits[chunk:chunk], sbuf[o..], &codes, &nbits) : 0; o += l2;
						sz l3 = l2 > 0 ? encode_huf_stream(lits[chunk * 2:chunk], sbuf[o..], &codes, &nbits) : 0; o += l3;
						sz l4 = l3 > 0 ? encode_huf_stream(lits[chunk * 3..], sbuf[o..], &codes, &nbits) : 0; o += l4;
						if (l1 > 0 && l2 > 0 && l3 > 0 && l4 > 0 && l1 <= 65535 && l2 <= 65535 && l3 <= 65535)
						{
							wr16_le(sbuf, 0, (uint)l1);
							wr16_le(sbuf, 2, (uint)l2);
							wr16_le(sbuf, 4, (uint)l3);
							stream_bytes = o;
						}
					}

					if (stream_bytes > 0)
					{
						sz comp_size = hdr_bytes + stream_bytes;
						sz lhdr_len = 0;
						if (!four_streams && n <= 1023 && comp_size <= 1023)
						{
							lhdr_len = 3;
						}
						else if (four_streams && n <= 1023 && comp_size <= 1023)
						{
							lhdr_len = 3;
						}
						else if (four_streams && n <= 16383 && comp_size <= 16383)
						{
							lhdr_len = 4;
						}
						else if (four_streams && n <= 262143 && comp_size <= 262143)
						{
							lhdr_len = 5;
						}
						if (lhdr_len > 0 && lhdr_len + comp_size < raw_total)
						{
							if (lhdr_len != max_hdr)
							{
								mem::move(dst.ptr + lhdr_len, lit_body.ptr, comp_size);
							}
							if (lhdr_len == 3)
							{
								uint sf = four_streams ? 1u : 0u;
								uint v = 2u | (sf << 2) | ((uint)n << 4) | ((uint)comp_size << 14);
								wr24_le(dst, 0, v);
							}
							else if (lhdr_len == 4)
							{
								uint v = 2u | (2u << 2) | ((uint)n << 4) | ((uint)comp_size << 18);
								wr32_le(dst, 0, v);
							}
							else
							{
								ulong v = 2UL | (3UL << 2) | ((ulong)n << 4) | ((ulong)comp_size << 22);
								dst[0] = (char)(v & 0xFFUL);
								dst[1] = (char)((v >> 8) & 0xFFUL);
								dst[2] = (char)((v >> 16) & 0xFFUL);
								dst[3] = (char)((v >> 24) & 0xFFUL);
								dst[4] = (char)((v >> 32) & 0xFFUL);
							}
							return lhdr_len + comp_size;
						}
					}
				}
			}
		}
	}

	// Fallback: Raw literals (lit_type = 0).
	if (n <= 31)
	{
		dst[0] = (char)((uint)n << 3);
	}
	else if (n <= 4095)
	{
		wr16_le(dst, 0, ((uint)n << 4) | (1u << 2));
	}
	else
	{
		wr24_le(dst, 0, ((uint)n << 4) | (3u << 2));
	}
	if (n > 0) mem::copy(dst.ptr + raw_hdr, lits.ptr, n);
	return raw_total;
}

fn sz encode_seq_table(uint[] counts, uint num_seq, short[] def_norm, uint def_log, uint max_sym, uint max_log, char[] dst, uint* mode_out, FseCTable* ct_out) @local
{
	uint active = 0;
	uint single_sym = 0;
	uint actual_max = 0;
	for (uint s = 0; s <= max_sym; s++)
	{
		if (counts[s] == 0) continue;
		active++;
		single_sym = s;
		actual_max = s;
	}
	if (active == 1)
	{
		*mode_out = 1;
		ct_out.build_rle((char)single_sym);
		dst[0] = (char)single_sym;
		return 1;
	}

	double def_bits = estimate_entropy_bits(counts, num_seq, def_norm, def_log, max_sym);
	bool use_custom = false;
	short[64] custom_norm;
	uint custom_log = 0;
	char[64] hdr_buf;
	sz hdr_len = 0;

	if (num_seq >= 32)
	{
		uint fse_log = pick_fse_log(num_seq, active, max_log);
		if (normalize_counts(counts, num_seq, actual_max, fse_log, custom_norm[..]))
		{
			if (try len = write_fse_ncount(hdr_buf[..], custom_norm[..], actual_max, fse_log))
			{
				double custom_bits = estimate_entropy_bits(counts, num_seq, custom_norm[..], fse_log, actual_max);
				if (custom_bits + (double)(len * 8) + 8.0 < def_bits)
				{
					use_custom = true;
					custom_log = fse_log;
					hdr_len = len;
				}
			}
		}
	}

	if (use_custom && ct_out.build(custom_norm[..], actual_max, custom_log))
	{
		*mode_out = 2;
		mem::copy(dst.ptr, &hdr_buf[0], hdr_len);
		return hdr_len;
	}

	*mode_out = 0;
	(void)ct_out.build(def_norm, max_sym, def_log);
	return 0;
}

fn sz encode_compressed_block(
	char[] src,
	sz blk_start,
	sz blk_end,
	char[] dst,
	uint[3]* rep,
	int[] head,
	int[] chain,
	uint hash_shift,
	uint chain_mask,
	uint max_probes,
	uint min_match,
	bool lazy,
	char[] lit_buf,
	Seq[] seq_buf,
) @local
{
	sz blk_len = blk_end - blk_start;
	sz pos = blk_start;
	sz anchor = blk_start;
	sz lit_len_total = 0;
	uint num_seq = 0;
	uint[3] cur_rep = *rep;

	while (pos + 4 <= blk_end && num_seq < MAX_SEQ_COUNT)
	{
		MatchCand m = find_best_match(src, pos, blk_end, 0, head, chain, hash_shift, chain_mask, max_probes, min_match, cur_rep);
		insert_pos(src, pos, blk_end, head, chain, hash_shift, chain_mask);
		if (m.len == 0)
		{
			if (!lazy && pos - anchor > 128)
			{
				pos += 2;
			}
			else
			{
				pos++;
			}
			continue;
		}

		// Optional lazy match check at pos + 1 for higher compression levels.
		if (lazy && pos + 5 <= blk_end)
		{
			MatchCand m2 = find_best_match(src, pos + 1, blk_end, 0, head, chain, hash_shift, chain_mask, max_probes, min_match, cur_rep);
			if (m2.len > m.len + 1u)
			{
				pos++;
				insert_pos(src, pos, blk_end, head, chain, hash_shift, chain_mask);
				m = m2;
			}
		}

		uint lit_len = (uint)(pos - anchor);
		if (lit_len > 0)
		{
			mem::copy(lit_buf.ptr + lit_len_total, src.ptr + anchor, (sz)lit_len);
			lit_len_total += (sz)lit_len;
		}

		// RFC 8878 §3.1.1.5 repeat offset encoding.
		uint offset_val;
		if (lit_len > 0)
		{
			if (m.offset == cur_rep[0])
			{
				offset_val = 1;
			}
			else if (m.offset == cur_rep[1])
			{
				offset_val = 2;
				cur_rep[1] = cur_rep[0];
				cur_rep[0] = m.offset;
			}
			else if (m.offset == cur_rep[2])
			{
				offset_val = 3;
				cur_rep[2] = cur_rep[1];
				cur_rep[1] = cur_rep[0];
				cur_rep[0] = m.offset;
			}
			else
			{
				offset_val = m.offset + 3u;
				cur_rep[2] = cur_rep[1];
				cur_rep[1] = cur_rep[0];
				cur_rep[0] = m.offset;
			}
		}
		else
		{
			if (m.offset == cur_rep[1])
			{
				offset_val = 1;
				cur_rep[1] = cur_rep[0];
				cur_rep[0] = m.offset;
			}
			else if (m.offset == cur_rep[2])
			{
				offset_val = 2;
				cur_rep[2] = cur_rep[1];
				cur_rep[1] = cur_rep[0];
				cur_rep[0] = m.offset;
			}
			else if (cur_rep[0] > 1u && m.offset == cur_rep[0] - 1u)
			{
				offset_val = 3;
				cur_rep[2] = cur_rep[1];
				cur_rep[1] = cur_rep[0];
				cur_rep[0] = m.offset;
			}
			else
			{
				offset_val = m.offset + 3u;
				cur_rep[2] = cur_rep[1];
				cur_rep[1] = cur_rep[0];
				cur_rep[0] = m.offset;
			}
		}

		uint ll_extra = 0;
		uint ml_extra = 0;
		uint of_extra = 0;
		char ll_code = encode_ll(lit_len, &ll_extra);
		char ml_code = encode_ml(m.len, &ml_extra);
		char of_code = encode_of(offset_val, &of_extra);
		seq_buf[num_seq++] = {
			.ll_extra = ll_extra,
			.ml_extra = ml_extra,
			.of_extra = of_extra,
			.ll_code = ll_code,
			.of_code = of_code,
			.ml_code = ml_code,
		};

		sz match_end = pos + (sz)m.len;
		sz ins_limit = lazy ? match_end : (pos + (sz)(m.len < 32 ? m.len : 32));
		for (sz k = pos + 1; k < ins_limit; k++)
		{
			insert_pos(src, k, blk_end, head, chain, hash_shift, chain_mask);
		}
		pos = match_end;
		anchor = pos;
	}

	sz tail = blk_end - anchor;
	if (tail > 0)
	{
		mem::copy(lit_buf.ptr + lit_len_total, src.ptr + anchor, tail);
		lit_len_total += tail;
	}

	// Encode literals section.
	sz p = encode_literals(lit_buf[:lit_len_total], dst);
	if (p >= blk_len) return 0;

	// Encode sequences section.
	if (num_seq == 0)
	{
		if (p + 1 >= blk_len) return 0;
		dst[p++] = 0;
		*rep = cur_rep;
		return p;
	}

	if (p + 4 >= blk_len) return 0;
	if (num_seq < 128)
	{
		dst[p++] = (char)num_seq;
	}
	else if (num_seq < 0x7F00)
	{
		dst[p++] = (char)((num_seq >> 8) + 128u);
		dst[p++] = (char)(num_seq & 0xFFu);
	}
	else
	{
		dst[p++] = 255;
		wr16_le(dst, p, num_seq - 0x7F00u);
		p += 2;
	}

	uint[36] ll_counts;
	uint[32] of_counts;
	uint[53] ml_counts;
	for (uint i = 0; i < num_seq; i++)
	{
		ll_counts[seq_buf[i].ll_code]++;
		of_counts[seq_buf[i].of_code]++;
		ml_counts[seq_buf[i].ml_code]++;
	}

	sz modes_pos = p++;
	uint ll_mode = 0;
	uint of_mode = 0;
	uint ml_mode = 0;
	FseCTable* ll_ct = mem::tnew(FseCTable);
	FseCTable* of_ct = mem::tnew(FseCTable);
	FseCTable* ml_ct = mem::tnew(FseCTable);
	short[] ll_def = LL_DEFAULT_NORM[..];
	short[] of_def = OF_DEFAULT_NORM[..];
	short[] ml_def = ML_DEFAULT_NORM[..];

	if (p + 192 > dst.len || p >= blk_len) return 0;
	p += encode_seq_table(ll_counts[..], num_seq, ll_def, LL_DEFAULT_LOG, 35, 9, dst[p..], &ll_mode, ll_ct);
	p += encode_seq_table(of_counts[..], num_seq, of_def, OF_DEFAULT_LOG, 31, 8, dst[p..], &of_mode, of_ct);
	p += encode_seq_table(ml_counts[..], num_seq, ml_def, ML_DEFAULT_LOG, 52, 9, dst[p..], &ml_mode, ml_ct);
	dst[modes_pos] = (char)((ll_mode << 6) | (of_mode << 4) | (ml_mode << 2));
	if (p >= blk_len) return 0;

	// Reverse-order sequence bitstream matching decode_compressed_block.
	RevBitWriter bw;
	bw.init(dst[p:blk_len - p]);
	Seq last = seq_buf[num_seq - 1];
	uint ll_state = ll_ct.init_state(last.ll_code);
	uint of_state = of_ct.init_state(last.of_code);
	uint ml_state = ml_ct.init_state(last.ml_code);
	bw.write(last.ll_extra, (uint)LL_BITS[last.ll_code]);
	bw.write(last.ml_extra, (uint)ML_BITS[last.ml_code]);
	bw.write(last.of_extra, (uint)last.of_code);

	for (uint i = num_seq - 1u; i > 0; i--)
	{
		Seq sq = seq_buf[i - 1u];
		of_ct.encode(&of_state, sq.of_code, &bw);
		ml_ct.encode(&ml_state, sq.ml_code, &bw);
		ll_ct.encode(&ll_state, sq.ll_code, &bw);
		bw.write(sq.ll_extra, (uint)LL_BITS[sq.ll_code]);
		bw.write(sq.ml_extra, (uint)ML_BITS[sq.ml_code]);
		bw.write(sq.of_extra, (uint)sq.of_code);
	}
	bw.write(ml_state, ml_ct.table_log);
	bw.write(of_state, of_ct.table_log);
	bw.write(ll_state, ll_ct.table_log);
	sz stream_bytes = bw.finish();
	if (bw.overflow) return 0;

	p += stream_bytes;
	if (p >= blk_len) return 0;
	*rep = cur_rep;
	return p;
}

fn char[]? compress_pure(Allocator allocator, char[] src, int level) => @pool()
{
	if (level < 1) level = 1;
	if (level > 22) level = 22;

	// Worst case: 18-byte frame header + 3-byte header per block + raw bytes.
	sz num_blocks = src.len == 0 ? 1 : (src.len + MAX_BLOCK_SIZE - 1) / MAX_BLOCK_SIZE;
	sz max_out = 18 + src.len + num_blocks * 4;
	char[] out = mem::talloc_array(char, max_out);
	sz out_pos = 0;

	// Frame header (RFC 8878 §3.1.1.1).
	wr32_le(out, out_pos, ZSTD_MAGIC);
	out_pos += 4;
	if (src.len <= WINDOW_SIZE)
	{
		if (src.len <= 255)
		{
			out[out_pos++] = 0x20; // single_seg=1, fcs_flag=0 (1-byte FCS)
			out[out_pos++] = (char)src.len;
		}
		else if (src.len <= 65791)
		{
			out[out_pos++] = 0x60; // single_seg=1, fcs_flag=1 (2-byte FCS - 256)
			wr16_le(out, out_pos, (uint)(src.len - 256));
			out_pos += 2;
		}
		else
		{
			out[out_pos++] = 0xA0; // single_seg=1, fcs_flag=2 (4-byte FCS)
			wr32_le(out, out_pos, (uint)src.len);
			out_pos += 4;
		}
	}
	else if ((ulong)src.len <= 0xFFFFFFFFUL)
	{
		out[out_pos++] = 0x80; // single_seg=0, fcs_flag=2 (4-byte FCS)
		out[out_pos++] = (char)WINDOW_DESC;
		wr32_le(out, out_pos, (uint)src.len);
		out_pos += 4;
	}
	else
	{
		out[out_pos++] = 0xC0; // single_seg=0, fcs_flag=3 (8-byte FCS)
		out[out_pos++] = (char)WINDOW_DESC;
		wr64_le(out, out_pos, (ulong)src.len);
		out_pos += 8;
	}

	if (src.len == 0)
	{
		out[out_pos++] = 0x01; // last=1, type=Raw(0), size=0
		out[out_pos++] = 0x00;
		out[out_pos++] = 0x00;
		char[] res = alloc::new_array(allocator, char, out_pos);
		mem::copy(res.ptr, out.ptr, out_pos);
		return res;
	}

	// Tune LZ77 tables by level.
	uint hash_bits = level >= 6 ? 16u : 15u;
	uint hash_shift = 32u - hash_bits;
	sz hash_size = (sz)1 << hash_bits;
	bool use_chain = level >= 3;
	uint chain_bits = level >= 6 ? 16u : 15u;
	uint chain_mask = ((uint)1 << chain_bits) - 1u;
	uint max_probes = level <= 2 ? 1u : (level <= 5 ? 6u : (level <= 9 ? 16u : 32u));
	uint min_match = level <= 2 ? 4u : 4u;
	bool lazy = level >= 6;

	int[] head = mem::talloc_array(int, hash_size);
	for (sz i = 0; i < head.len; i++) head[i] = -1;
	int[] chain;
	if (use_chain)
	{
		chain = mem::talloc_array(int, (sz)1 << chain_bits);
		for (sz i = 0; i < chain.len; i++) chain[i] = -1;
	}

	char[] lit_buf = mem::talloc_array(char, MAX_BLOCK_SIZE);
	Seq[] seq_buf = mem::talloc_array(Seq, (sz)MAX_SEQ_COUNT);
	char[] comp_buf = mem::talloc_array(char, MAX_BLOCK_SIZE + 256);

	uint[3] rep = { 1, 4, 8 };
	sz blk_start = 0;
	while (blk_start < src.len)
	{
		sz blk_end = blk_start + MAX_BLOCK_SIZE;
		if (blk_end > src.len) blk_end = src.len;
		sz blk_len = blk_end - blk_start;
		uint last_bit = blk_end == src.len ? 1u : 0u;

		// Check RLE block first (does not change rep).
		if (blk_len >= 3)
		{
			char b0 = src[blk_start];
			bool all_eq = true;
			for (sz i = blk_start + 1; i < blk_end; i++)
			{
				if (src[i] != b0)
				{
					all_eq = false;
					break;
				}
			}
			if (all_eq)
			{
				wr24_le(out, out_pos, ((uint)blk_len << 3) | (1u << 1) | last_bit);
				out_pos += 3;
				out[out_pos++] = b0;
				blk_start = blk_end;
				continue;
			}
		}

		sz comp_len = 0;
		if (blk_len >= 16)
		{
			uint[3] saved_rep = rep;
			comp_len = encode_compressed_block(
				src, blk_start, blk_end, comp_buf, &rep,
				head, chain, hash_shift, chain_mask, max_probes, min_match, lazy,
				lit_buf, seq_buf);
			// Raw blocks do not update repeat offsets.
			if (comp_len == 0 || comp_len >= blk_len)
			{
				rep = saved_rep;
				comp_len = 0;
			}
		}

		if (comp_len > 0)
		{
			wr24_le(out, out_pos, ((uint)comp_len << 3) | (2u << 1) | last_bit);
			out_pos += 3;
			mem::copy(out.ptr + out_pos, comp_buf.ptr, comp_len);
			out_pos += comp_len;
		}
		else
		{
			wr24_le(out, out_pos, ((uint)blk_len << 3) | last_bit);
			out_pos += 3;
			mem::copy(out.ptr + out_pos, src.ptr + blk_start, blk_len);
			out_pos += blk_len;
		}
		blk_start = blk_end;
	}

	char[] res = alloc::new_array(allocator, char, out_pos);
	mem::copy(res.ptr, out.ptr, out_pos);
	return res;
}
