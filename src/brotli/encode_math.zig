//! The encoder's shared numeric helpers: the reference's `FastLog2` table,
//! its entropy floor (`BrotliBitsEntropy`), and `Log2FloorNonZero`.
//!
//! Ported from google/brotli v1.2.1 `c/enc/fast_log.c` and
//! `c/enc/fast_log.h` (`THIRD_PARTY.md`). The table and the floating-point
//! accumulation order are wire constants: `ShouldCompress`, `ShouldMergeBlock`
//! and q1's `ShouldCompress` compare against them, so a different rounding
//! flips a meta-block decision and moves the stream.

const std = @import("std");
const assert = std.debug.assert;

/// The reference's `Log2FloorNonZero`: the index of the highest set bit.
pub fn log2FloorNonZero(n: usize) u32 {
    assert(n != 0);
    return @bitSizeOf(usize) - 1 - @as(u32, @clz(n));
}

/// The reference's `kBrotliLog2Table`: log2 of 0..255, 16 digits, as
/// `c/enc/fast_log.c` prints them. The entropy sample's threshold comparison
/// is a floating-point one, so the table is a wire constant.
/// The reference's `BROTLI_LITERAL_BYTE_SCORE`: the score of one copied
/// byte the greedy matcher uses to compare candidates.
pub const literal_byte_score = 135;
/// The reference's `BROTLI_DISTANCE_BIT_PENALTY`.
pub const distance_bit_penalty = 30;
/// `BROTLI_SCORE_BASE`: "score must be positive after applying maximal
/// penalty". The constant cancels from every comparison; it is here for the
/// port's arithmetic to read like the reference's.
pub const score_base = distance_bit_penalty * 8 * @sizeOf(usize);

/// The reference's `BackwardReferenceScore`: copy length rewarded, distance
/// penalized by its log2.
pub fn backwardReferenceScore(copy_length: usize, backward: usize) u64 {
    return score_base + literal_byte_score * copy_length -
        distance_bit_penalty * log2FloorNonZero(backward);
}

/// The reference's `BackwardReferenceScoreUsingLastDistance`.
pub fn backwardReferenceScoreUsingLastDistance(copy_length: usize) u64 {
    return literal_byte_score * copy_length + score_base + 15;
}

/// The reference's `BackwardReferencePenaltyUsingLastDistance`: the score
/// penalty for a last-distance candidate that is not the most recent one.
pub fn backwardReferencePenaltyUsingLastDistance(distance_short_code: usize) u64 {
    return 39 + ((@as(u32, 0x1CA10) >> @as(u5, @intCast(distance_short_code & 0xE))) & 0xE);
}

pub const log2_table = [256]f64{
    0.0,                0.0,                1.0,                1.5849624872207642,
    2.0,                2.3219280242919922, 2.5849626064300537, 2.8073549270629883,
    3.0,                3.1699249744415283, 3.3219280242919922, 3.4594316482543945,
    3.5849626064300537, 3.7004396915435791, 3.8073549270629883, 3.9068906307220459,
    4.0,                4.0874629020690918, 4.1699252128601074, 4.2479276657104492,
    4.3219280242919922, 4.3923172950744629, 4.4594316482543945, 4.523561954498291,
    4.5849623680114746, 4.6438560485839844, 4.7004399299621582, 4.754887580871582,
    4.8073549270629883, 4.8579812049865723, 4.9068903923034668, 4.9541964530944824,
    5.0,                5.0443940162658691, 5.0874629020690918, 5.1292829513549805,
    5.1699252128601074, 5.2094535827636719, 5.2479276657104492, 5.2854022979736328,
    5.3219280242919922, 5.3575520515441895, 5.3923172950744629, 5.426264762878418,
    5.4594316482543945, 5.4918532371520996, 5.523561954498291,  5.554588794708252,
    5.5849623680114746, 5.6147098541259766, 5.6438560485839844, 5.6724252700805664,
    5.7004399299621582, 5.7279205322265625, 5.754887580871582,  5.7813596725463867,
    5.8073549270629883, 5.8328900337219238, 5.8579812049865723, 5.8826432228088379,
    5.9068903923034668, 5.9307374954223633, 5.9541964530944824, 5.9772801399230957,
    6.0,                6.0223679542541504, 6.0443940162658691, 6.0660891532897949,
    6.0874629020690918, 6.1085243225097656, 6.1292829513549805, 6.1497468948364258,
    6.1699252128601074, 6.1898245811462402, 6.2094535827636719, 6.2288188934326172,
    6.2479276657104492, 6.2667865753173828, 6.2854022979736328, 6.3037805557250977,
    6.3219280242919922, 6.3398499488830566, 6.3575520515441895, 6.3750395774841309,
    6.3923172950744629, 6.409390926361084,  6.426264762878418,  6.4429435729980469,
    6.4594316482543945, 6.4757332801818848, 6.4918532371520996, 6.5077948570251465,
    6.523561954498291,  6.539158821105957,  6.554588794708252,  6.5698556900024414,
    6.5849623680114746, 6.5999126434326172, 6.6147098541259766, 6.6293563842773438,
    6.6438560485839844, 6.6582117080688477, 6.6724252700805664, 6.6865005493164062,
    6.7004399299621582, 6.7142453193664551, 6.7279205322265625, 6.7414669990539551,
    6.754887580871582,  6.7681841850280762, 6.7813596725463867, 6.7944159507751465,
    6.8073549270629883, 6.8201789855957031, 6.8328900337219238, 6.8454899787902832,
    6.8579812049865723, 6.8703646659851074, 6.8826432228088379, 6.8948178291320801,
    6.9068903923034668, 6.9188632965087891, 6.9307374954223633, 6.9425144195556641,
    6.9541964530944824, 6.9657840728759766, 6.9772801399230957, 6.9886846542358398,
    7.0,                7.0112271308898926, 7.0223679542541504, 7.0334229469299316,
    7.0443940162658691, 7.0552825927734375, 7.0660891532897949, 7.0768156051635742,
    7.0874629020690918, 7.0980319976806641, 7.1085243225097656, 7.1189413070678711,
    7.1292829513549805, 7.1395511627197266, 7.1497468948364258, 7.1598711013793945,
    7.1699252128601074, 7.1799092292785645, 7.1898245811462402, 7.1996722221374512,
    7.2094535827636719, 7.2191686630249023, 7.2288188934326172, 7.2384047508239746,
    7.2479276657104492, 7.257387638092041,  7.2667865753173828, 7.2761244773864746,
    7.2854022979736328, 7.2946205139160156, 7.3037805557250977, 7.3128829002380371,
    7.3219280242919922, 7.3309168815612793, 7.3398499488830566, 7.3487281799316406,
    7.3575520515441895, 7.3663220405578613, 7.3750395774841309, 7.3837041854858398,
    7.3923172950744629, 7.4008793830871582, 7.409390926361084,  7.4178524017333984,
    7.426264762878418,  7.4346280097961426, 7.4429435729980469, 7.4512109756469727,
    7.4594316482543945, 7.4676055908203125, 7.4757332801818848, 7.4838156700134277,
    7.4918532371520996, 7.4998459815979004, 7.5077948570251465, 7.5156998634338379,
    7.523561954498291,  7.5313816070556641, 7.539158821105957,  7.5468945503234863,
    7.554588794708252,  7.5622425079345703, 7.5698556900024414, 7.5774288177490234,
    7.5849623680114746, 7.5924568176269531, 7.5999126434326172, 7.607330322265625,
    7.6147098541259766, 7.6220517158508301, 7.6293563842773438, 7.636624813079834,
    7.6438560485839844, 7.6510515213012695, 7.6582117080688477, 7.6653361320495605,
    7.6724252700805664, 7.6794800758361816, 7.6865005493164062, 7.6934871673583984,
    7.7004399299621582, 7.7073593139648438, 7.7142453193664551, 7.7210993766784668,
    7.7279205322265625, 7.7347097396850586, 7.7414669990539551, 7.7481927871704102,
    7.754887580871582,  7.7615513801574707, 7.7681841850280762, 7.7747869491577148,
    7.7813596725463867, 7.7879023551940918, 7.7944159507751465, 7.8008999824523926,
    7.8073549270629883, 7.8137812614440918, 7.8201789855957031, 7.8265485763549805,
    7.8328900337219238, 7.8392038345336914, 7.8454899787902832, 7.8517489433288574,
    7.8579812049865723, 7.8641862869262695, 7.8703646659851074, 7.8765168190002441,
    7.8826432228088379, 7.8887434005737305, 7.8948178291320801, 7.9008669853210449,
    7.9068903923034668, 7.9128894805908203, 7.9188632965087891, 7.9248123168945312,
    7.9307374954223633, 7.9366378784179688, 7.9425144195556641, 7.9483671188354492,
    7.9541964530944824, 7.9600019454956055, 7.9657840728759766, 7.9715437889099121,
    7.9772801399230957, 7.9829936027526855, 7.9886846542358398, 7.9943532943725586,
};

/// The reference's `FastLog2`: the table below 256, `log2` above.
pub fn fastLog2(v: usize) f64 {
    if (v < log2_table.len) return log2_table[v];
    return @log2(@as(f64, @floatFromInt(v)));
}

/// The reference's `BrotliPopulationCost` (`bit_cost_inc.h`): the estimated
/// bit cost of a histogram of `data.len` symbols with total count
/// `total_count`, in the reference's double evaluation order. Used by the
/// q10/q11 splitter, clustering, and distance-parameter search.
pub fn populationCost(data: []const u32, total_count: usize) f64 {
    const k_one_symbol: f64 = 12;
    const k_two_symbol: f64 = 20;
    const k_three_symbol: f64 = 28;
    const k_four_symbol: f64 = 37;
    if (total_count == 0) return k_one_symbol;
    var count: usize = 0;
    var s: [5]usize = undefined;
    for (data, 0..) |value, i| {
        if (value > 0) {
            s[count] = i;
            count += 1;
            if (count > 4) break;
        }
    }
    if (count == 1) return k_one_symbol;
    if (count == 2) return k_two_symbol + @as(f64, @floatFromInt(total_count));
    if (count == 3) {
        const histo0 = data[s[0]];
        const histo1 = data[s[1]];
        const histo2 = data[s[2]];
        const histomax = @max(histo0, @max(histo1, histo2));
        return k_three_symbol +
            @as(f64, @floatFromInt(2 * (histo0 + histo1 + histo2) - histomax));
    }
    if (count == 4) {
        var histo: [4]u32 = undefined;
        for (0..4) |i| histo[i] = data[s[i]];
        // The reference's in-place descending sort.
        for (0..4) |i| {
            var j = i + 1;
            while (j < 4) : (j += 1) {
                if (histo[j] > histo[i]) {
                    const tmp = histo[j];
                    histo[j] = histo[i];
                    histo[i] = tmp;
                }
            }
        }
        const h23: u32 = histo[2] + histo[3];
        const histomax = @max(h23, histo[0]);
        var value = k_four_symbol + @as(f64, @floatFromInt(3 * h23));
        value += @as(f64, @floatFromInt(2 * (histo[0] + histo[1])));
        value -= @as(f64, @floatFromInt(histomax));
        return value;
    }
    // Five or more symbols: entropy plus an RLE-aware code-length-code cost.
    var max_depth: usize = 1;
    var depth_histo: [18]u32 = @splat(0);
    const log2total = fastLog2(total_count);
    var bits: f64 = 0;
    var i: usize = 0;
    while (i < data.len) {
        if (data[i] > 0) {
            const log2p = log2total - fastLog2(data[i]);
            var depth: usize = @intFromFloat(log2p + 0.5);
            bits += @as(f64, @floatFromInt(data[i])) * log2p;
            if (depth > 15) depth = 15;
            if (depth > max_depth) max_depth = depth;
            depth_histo[depth] += 1;
            i += 1;
        } else {
            var reps: u32 = 1;
            var k = i + 1;
            while (k < data.len and data[k] == 0) : (k += 1) reps += 1;
            i += reps;
            if (i == data.len) break;
            if (reps < 3) {
                depth_histo[0] += reps;
            } else {
                reps -= 2;
                while (reps > 0) {
                    depth_histo[17] += 1;
                    bits += 3;
                    reps >>= 3;
                }
            }
        }
    }
    bits += @as(f64, @floatFromInt(18 + 2 * max_depth));
    bits += bitsEntropy(&depth_histo);
    return bits;
}

/// The reference's `BrotliBitsEntropy`: the population's entropy in bits,
/// floored at one bit per sample.
pub fn bitsEntropy(population: []const u32) f64 {
    var sum: usize = 0;
    var retval: f64 = 0;
    for (population) |p| {
        sum += p;
        retval -= @as(f64, @floatFromInt(p)) * fastLog2(p);
    }
    if (sum != 0) retval += @as(f64, @floatFromInt(sum)) * fastLog2(sum);
    if (retval < @as(f64, @floatFromInt(sum))) retval = @as(f64, @floatFromInt(sum));
    return retval;
}
