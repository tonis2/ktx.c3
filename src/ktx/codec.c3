// Friendly format names and the RGBA8 <-> VkFormat conversion pipeline.
// Shared by the CLI and the C API (src/capi); depends only on ktx::* modules,
// so it stays free of image.c3l / getopt.
module ktx::codec;
import ktx::vk, ktx::bcn, ktx::bc7, ktx::etc2, ktx::basis;

faultdef UNKNOWN_FORMAT, UNSUPPORTED_INPUT;

struct FormatAlias
{
	String alias_name;
	uint format;
}

const FormatAlias[] ALIASES = {
	{ "r8", vk::R8_UNORM },
	{ "r8-srgb", vk::R8_SRGB },
	{ "rg8", vk::R8G8_UNORM },
	{ "rg8-srgb", vk::R8G8_SRGB },
	{ "rgb8", vk::R8G8B8_UNORM },
	{ "rgb8-srgb", vk::R8G8B8_SRGB },
	{ "rgba8", vk::R8G8B8A8_UNORM },
	{ "rgba8-srgb", vk::R8G8B8A8_SRGB },
	{ "r16", vk::R16_UNORM },
	{ "rg16", vk::R16G16_UNORM },
	{ "rgba16", vk::R16G16B16A16_UNORM },
	{ "bc1", vk::BC1_RGB_UNORM },
	{ "bc1-srgb", vk::BC1_RGB_SRGB },
	{ "bc3", vk::BC3_UNORM },
	{ "bc3-srgb", vk::BC3_SRGB },
	{ "bc4", vk::BC4_UNORM },
	{ "bc5", vk::BC5_UNORM },
	{ "bc7", vk::BC7_UNORM },
	{ "bc7-srgb", vk::BC7_SRGB },
};

<* Resolve a friendly alias ("bc7-srgb") or exact VkFormat name ("BC7_SRGB"). *>
fn uint? parse_format(String name)
{
	foreach (a : ALIASES)
	{
		if (a.alias_name == name) return a.format;
	}
	// Exact names, case-sensitive scan over the supported id range.
	for (uint f = 1; f <= vk::ASTC_12X12_SRGB; ++f)
	{
		vk::FormatInfo? fi = vk::info(f);
		if (try fi && fi.name == name) return f;
	}
	return UNKNOWN_FORMAT~;
}

<*
 Recognize the basis_universal format aliases and decode them into the encoder
 format id (ETC1S / UASTC_4X4) plus an sRGB flag. Returns false for anything
 handled by the VkFormat pipeline. "-linear" selects linear colorspace; the
 bare name is sRGB (color).
*>
fn bool is_basis_format(String name, uint* fmt, bool* srgb)
{
	switch (name)
	{
		case "etc1s":         *fmt = basis::ETC1S;     *srgb = true;  return true;
		case "etc1s-linear":  *fmt = basis::ETC1S;     *srgb = false; return true;
		case "uastc":         *fmt = basis::UASTC_4X4; *srgb = true;  return true;
		case "uastc-linear":  *fmt = basis::UASTC_4X4; *srgb = false; return true;
		default:              return false;
	}
}

<* Encode one RGBA8 image into the texture's VkFormat representation. *>
fn char[]? encode_image(Allocator allocator, uint format, char[] rgba, uint w, uint h)
{
	vk::FormatInfo fi = vk::info(format)!;
	sz pixels = (sz)w * (sz)h;
	switch (format)
	{
		case vk::BC1_RGB_UNORM:
		case vk::BC1_RGB_SRGB:
			return bcn::encode(allocator, bcn::BcnFormat.BC1, rgba, w, h);
		case vk::BC3_UNORM:
		case vk::BC3_SRGB:
			return bcn::encode(allocator, bcn::BcnFormat.BC3, rgba, w, h);
		case vk::BC4_UNORM:
			return bcn::encode(allocator, bcn::BcnFormat.BC4, rgba, w, h);
		case vk::BC5_UNORM:
			return bcn::encode(allocator, bcn::BcnFormat.BC5, rgba, w, h);
		case vk::BC7_UNORM:
		case vk::BC7_SRGB:
			bool has_alpha = false;
			for (sz i = 3; i < rgba.len; i += 4)
			{
				if (rgba[i] != 255)
				{
					has_alpha = true;
					break;
				}
			}
			return bc7::encode(allocator, rgba, w, h, has_alpha);
		default:
			break;
	}
	switch (fi.kind)
	{
		case U8:
			// Channel extraction from RGBA8.
			uint c = fi.channels;
			char[] out = alloc::new_array(allocator, char, pixels * (sz)c);
			for (sz p = 0; p < pixels; ++p)
			{
				for (uint k = 0; k < c; ++k)
				{
					uint src = k;
					if (fi.bgr && (k == 0 || k == 2)) src = 2 - k;
					out[p * (sz)c + (sz)k] = rgba[p * 4 + (sz)src];
				}
			}
			return out;
		case U16:
			// Upscale 8-bit source to 16-bit little-endian (v * 257).
			uint c = fi.channels;
			char[] out = alloc::new_array(allocator, char, pixels * (sz)c * 2);
			for (sz p = 0; p < pixels; ++p)
			{
				for (uint k = 0; k < c; ++k)
				{
					ushort v = (ushort)rgba[p * 4 + (sz)k] * 257;
					out[(p * (sz)c + (sz)k) * 2] = (char)v;
					out[(p * (sz)c + (sz)k) * 2 + 1] = (char)(v >> 8);
				}
			}
			return out;
		default:
			return UNSUPPORTED_INPUT~;
	}
}

<*
 Decode one image of the texture back to RGBA8. The signed BC4, BC5 and EAC
 formats are refused: their values don't fit unsigned bytes.
*>
fn char[]? decode_image(Allocator allocator, uint format, char[] data, uint w, uint h)
{
	vk::FormatInfo fi = vk::info(format)!;
	sz pixels = (sz)w * (sz)h;
	switch (format)
	{
		case vk::BC1_RGB_UNORM:
		case vk::BC1_RGB_SRGB:
		case vk::BC1_RGBA_UNORM:
		case vk::BC1_RGBA_SRGB:
			return bcn::decode(allocator, bcn::BcnFormat.BC1, data, w, h);
		case vk::BC3_UNORM:
		case vk::BC3_SRGB:
			return bcn::decode(allocator, bcn::BcnFormat.BC3, data, w, h);
		case vk::BC4_UNORM:
			return bcn::decode(allocator, bcn::BcnFormat.BC4, data, w, h);
		case vk::BC5_UNORM:
			return bcn::decode(allocator, bcn::BcnFormat.BC5, data, w, h);
		case vk::BC7_UNORM:
		case vk::BC7_SRGB:
			return bc7::decode(allocator, data, w, h);
		case vk::ETC2_R8G8B8_UNORM:
		case vk::ETC2_R8G8B8_SRGB:
			return etc2::decode(allocator, RGB, data, w, h);
		case vk::ETC2_R8G8B8A1_UNORM:
		case vk::ETC2_R8G8B8A1_SRGB:
			return etc2::decode(allocator, RGB_A1, data, w, h);
		case vk::ETC2_R8G8B8A8_UNORM:
		case vk::ETC2_R8G8B8A8_SRGB:
			return etc2::decode(allocator, RGBA, data, w, h);
		case vk::EAC_R11_UNORM:
			return etc2::decode(allocator, R11, data, w, h);
		case vk::EAC_R11G11_UNORM:
			return etc2::decode(allocator, RG11, data, w, h);
		default:
			break;
	}
	switch (fi.kind)
	{
		case U8:
			uint c = fi.channels;
			if (data.len < pixels * (sz)c) return UNSUPPORTED_INPUT~;
			char[] out = alloc::new_array(allocator, char, pixels * 4);
			for (sz p = 0; p < pixels; ++p)
			{
				char[4] px = { 0, 0, 0, 255 };
				for (uint k = 0; k < c; ++k)
				{
					uint dst = k;
					if (fi.bgr && (k == 0 || k == 2)) dst = 2 - k;
					px[dst] = data[p * (sz)c + (sz)k];
				}
				if (c == 1)
				{
					px[1] = px[0];
					px[2] = px[0];   // grayscale expand
				}
				out[p * 4:4] = px[..];
			}
			return out;
		case U16:
			uint c = fi.channels;
			if (data.len < pixels * (sz)c * 2) return UNSUPPORTED_INPUT~;
			char[] out = alloc::new_array(allocator, char, pixels * 4);
			for (sz p = 0; p < pixels; ++p)
			{
				char[4] px = { 0, 0, 0, 255 };
				for (uint k = 0; k < c; ++k)
				{
					px[k] = data[(p * (sz)c + (sz)k) * 2 + 1];   // high byte ≈ 8-bit value
				}
				if (c == 1)
				{
					px[1] = px[0];
					px[2] = px[0];
				}
				out[p * 4:4] = px[..];
			}
			return out;
		default:
			return UNSUPPORTED_INPUT~;
	}
}
