module ktx_tests @test;
import ktx::zstd;
import ktx::basis;
import ktx::container;

fn void zstd_roundtrip()
{
	char[] data = "hello hello hello hello hello ktx2 texture data data data".copy(mem);
	defer free(data);

	char[] compressed = zstd::compress(mem, data)!!;
	defer free(compressed);
	assert(compressed.len > 0);

	char[] restored = zstd::decompress(mem, compressed, data.len)!!;
	defer free(restored);
	assert(restored == data);

	char[] pure = zstd::decompress_pure(mem, compressed, data.len)!!;
	defer free(pure);
	assert(pure == data);
}

fn void zstd_pure_rle_and_raw()
{
	// RLE-heavy buffer
	char[] rle = alloc::new_array(mem, char, 4096);
	defer free(rle);
	for (sz i = 0; i < rle.len; i++) rle[i] = 0x5A;
	char[] rle_c = zstd::compress(mem, rle, 3)!!;
	defer free(rle_c);
	char[] rle_d = zstd::decompress_pure(mem, rle_c, rle.len)!!;
	defer free(rle_d);
	assert(rle_d == rle);

	// Incompressible pseudo-random buffer (forces Raw blocks / Raw literals)
	char[] rnd = alloc::new_array(mem, char, 8192);
	defer free(rnd);
	uint s = 0x12345678;
	for (sz i = 0; i < rnd.len; i++)
	{
		s = s * 1664525u + 1013904223u;
		rnd[i] = (char)(s >> 24);
	}
	char[] rnd_c = zstd::compress(mem, rnd, 3)!!;
	defer free(rnd_c);
	char[] rnd_d = zstd::decompress_pure(mem, rnd_c, rnd.len)!!;
	defer free(rnd_d);
	assert(rnd_d == rnd);

	// Tiny buffer
	char[] tiny = "abc".copy(mem);
	defer free(tiny);
	char[] tiny_c = zstd::compress(mem, tiny, 3)!!;
	defer free(tiny_c);
	char[] tiny_d = zstd::decompress_pure(mem, tiny_c, tiny.len)!!;
	defer free(tiny_d);
	assert(tiny_d == tiny);
}

fn void zstd_pure_multiblock_and_huffman()
{
	// >200 KB structured multi-block payload exercising Treeless Huffman, repeat offsets, and FSE tables.
	sz n = 220 * 1024;
	char[] data = alloc::new_array(mem, char, n);
	defer free(data);
	String phrase = "Kiln KTX2 procedural PBR texture normal roughness metallic AO clearcoat transmission! ";
	for (sz i = 0; i < n; i++)
	{
		uint noise = (uint)((i * 2654435761u) >> 24);
		data[i] = (i % 7 == 0) ? (char)(noise & 0x3F) : phrase[i % phrase.len];
	}

	int[3] levels = { 1, 3, 9 };
	foreach (lvl : levels)
	{
		char[] comp = zstd::compress(mem, data, lvl)!!;
		defer free(comp);
		char[] pure = zstd::decompress_pure(mem, comp, data.len)!!;
		defer free(pure);
		assert(pure == data);
	}
}

fn void zstd_pure_ktx2_uastc_roundtrip()
{
	uint w = 128;
	uint h = 128;
	char[] rgba = alloc::new_array(mem, char, (sz)w * h * 4);
	defer free(rgba);
	for (uint y = 0; y < h; y++)
	{
		for (uint x = 0; x < w; x++)
		{
			sz o = ((sz)y * w + x) * 4;
			rgba[o + 0] = (char)((x * 2) ^ (y * 3));
			rgba[o + 1] = (char)((y * 2) + ((x / 8) * 19));
			rgba[o + 2] = (char)(((x + y) & 255));
			rgba[o + 3] = 255;
		}
	}
	char[][1] imgs = { rgba };
	char[] ktx2 = basis::encode(mem, basis::UASTC_4X4, imgs[..], w, h, basis::TexType.D2, { .effort = 2, .mipmaps = true })!!;
	defer free(ktx2);

	container::Texture tex = container::read(mem, ktx2)!!;
	defer tex.free();
	assert(tex.scheme == container::Scheme.ZSTD);

	// Verify every mip level payload decompresses identically with decompress_pure.
	for (sz l = 0; l < tex.levels.len; l++)
	{
		sz at = container::HEADER_SIZE + l * container::LEVEL_ENTRY_SIZE;
		ulong offset = 0;
		ulong length = 0;
		ulong uncomp = 0;
		for (sz i = 0; i < 8; i++) offset |= (ulong)ktx2[at + i] << (i * 8);
		for (sz i = 0; i < 8; i++) length |= (ulong)ktx2[at + 8 + i] << (i * 8);
		for (sz i = 0; i < 8; i++) uncomp |= (ulong)ktx2[at + 16 + i] << (i * 8);
		char[] pure = zstd::decompress_pure(mem, ktx2[(sz)offset:(sz)length], (sz)uncomp)!!;
		defer free(pure);
		assert(pure == tex.levels[l]);
	}
}
