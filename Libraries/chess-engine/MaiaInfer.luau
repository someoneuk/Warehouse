--!native
--!optimize 2
local CONFIG = {
    Url = "https://raw.githubusercontent.com/someoneuk/Warehouse/refs/heads/main/Libraries/chess-engine/maia.luau",
}

local taskLib = task -- nil outside Roblox

local function yieldFrame()
    if taskLib and taskLib.wait then pcall(taskLib.wait) end
end

local readf32, writef32, readi8 = buffer.readf32, buffer.writef32, buffer.readi8

----------------------------------------------------------------------
-- fetch + decode weights into one flat float32 buffer
----------------------------------------------------------------------
local function fetchMaiaData()
    assert(game and game.HttpGet, "MaiaInfer: game:HttpGet unavailable in this environment")
    local src = game:HttpGet(CONFIG.Url)
    local fn, err = loadstring(src)
    assert(fn, "MaiaInfer: fetched module failed to load: " .. tostring(err))
    return fn()
end

local B64REV = {}
do
    local chars = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
    for i = 1, #chars do B64REV[string.sub(chars, i, i)] = i - 1 end
    B64REV["="] = 0
end

local function decodeBase64(s)
    s = string.gsub(s, "%s", "")
    local n = #s
    local pad = 0
    if string.sub(s, n - 1, n) == "==" then pad = 2
    elseif string.sub(s, n, n) == "=" then pad = 1 end
    local out = {}
    local i = 1
    while i + 3 <= n do
        local a = B64REV[string.sub(s, i, i)] or 0
        local b = B64REV[string.sub(s, i + 1, i + 1)] or 0
        local c = B64REV[string.sub(s, i + 2, i + 2)] or 0
        local d = B64REV[string.sub(s, i + 3, i + 3)] or 0
        local v = (((a * 64) + b) * 64 + c) * 64 + d
        out[#out + 1] = string.char(math.floor(v / 65536) % 256,
            math.floor(v / 256) % 256, v % 256)
        i = i + 4
    end
    local raw = table.concat(out)
    if pad > 0 then raw = string.sub(raw, 1, #raw - pad) end
    return raw
end

local Data = fetchMaiaData()
local rawBuf = buffer.fromstring(decodeBase64(Data.WeightsBase64))
assert(buffer.len(rawBuf) == Data.TotalParams, "MaiaInfer: decoded size mismatch")

local WF = buffer.create(Data.TotalParams * 4) -- dequantized weights, float offsets
local Lpos = {} -- tensor name -> float offset (element index) in WF
for _, layer in ipairs(Data.Layers) do
    Lpos[layer.name] = layer.offset
    local byteOff = layer.offset
    local fOff = layer.offset * 4
    local scale, zp = layer.scale, layer.zeroPoint
    for j = 0, layer.numel - 1 do
        writef32(WF, fOff + j * 4, (readi8(rawBuf, byteOff + j) - zp) * scale)
    end
end
rawBuf = nil

local function zeros(n)
    local t = {}
    for i = 1, n do t[i] = 0 end
    return t
end

-- Conv spec: weights stay in WF at wOff; BN folded into per-channel scale/bias applied after the sum.
local function makeConv(prefix, cin, cout, k, hasBN)
    local spec = { wOff = Lpos[prefix .. ".weights"], cin = cin, cout = cout, k = k,
        scale = zeros(cout), bias = zeros(cout) }
    if hasBN then
        local ms = Lpos[prefix .. ".bn_means"]
        local vs = Lpos[prefix .. ".bn_stddivs"]
        local gs = Lpos[prefix .. ".bn_gammas"]
        local bs = Lpos[prefix .. ".bn_betas"]
        for oc = 0, cout - 1 do
            local s = readf32(WF, (gs + oc) * 4) / math.sqrt(readf32(WF, (vs + oc) * 4) + 1e-5)
            spec.scale[oc + 1] = s
            spec.bias[oc + 1] = readf32(WF, (bs + oc) * 4) - readf32(WF, (ms + oc) * 4) * s
        end
    else
        local bs = Lpos[prefix .. ".biases"]
        for oc = 0, cout - 1 do
            spec.scale[oc + 1] = 1
            spec.bias[oc + 1] = readf32(WF, (bs + oc) * 4)
        end
    end
    return spec
end

local Conv = {}
Conv.input = makeConv("input", 112, 64, 3, true)
Conv.res1, Conv.res2 = {}, {}
for blk = 0, 5 do
    Conv.res1[blk] = makeConv("residual." .. blk .. ".conv1", 64, 64, 3, true)
    Conv.res2[blk] = makeConv("residual." .. blk .. ".conv2", 64, 64, 3, true)
end
Conv.policy1 = makeConv("policy1", 64, 64, 3, true)
Conv.policy = makeConv("policy", 64, 80, 3, false)
Conv.value = makeConv("value", 64, 32, 1, true)

local SE = {}
for blk = 0, 5 do
    local p = "residual." .. blk .. ".se."
    SE[blk] = { w1 = Lpos[p .. "w1"], b1 = Lpos[p .. "b1"], w2 = Lpos[p .. "w2"], b2 = Lpos[p .. "b2"] }
end
local FC1W, FC1B = Lpos["ip1_val_w"], Lpos["ip1_val_b"]
local FC2W, FC2B = Lpos["ip2_val_w"], Lpos["ip2_val_b"]

-- Preallocated activation buffers, reused by every Infer call (not reentrant).
local function actBuf(channels) return buffer.create(channels * 64 * 4) end
local inBuf = actBuf(112)
local bufA, bufB, bufC = actBuf(64), actBuf(64), actBuf(64)
local polBuf = actBuf(80)
local valBuf = actBuf(32)
local pooledBuf = buffer.create(64 * 4)
local hidBuf = buffer.create(8 * 4)
local excBuf = buffer.create(128 * 4)
local hvBuf = buffer.create(128 * 4)

----------------------------------------------------------------------
-- forward pass. Activations: buffers indexed by (channel*64 + sq) floats.
----------------------------------------------------------------------
local TAPS = {}
for sq = 0, 63 do
    local f, r = sq % 8, math.floor(sq / 8)
    local taps = {}
    for ky = -1, 1 do
        local rr = r + ky
        if rr >= 0 and rr < 8 then
            for kx = -1, 1 do
                local ff = f + kx
                if ff >= 0 and ff < 8 then
                    taps[#taps + 1] = { (rr - r) * 8 + (ff - f), (ky + 1) * 3 + (kx + 1) + 1 }
                end
            end
        end
    end
    TAPS[sq + 1] = taps
end

local function dot(wFloatOff, inpBuf, inFloatOff, len)
    local wB = wFloatOff * 4
    local iB = inFloatOff * 4
    local s1, s2, s3, s4 = 0, 0, 0, 0
    local limit = len - (len % 4)
    local i = 0
    while i < limit do
        s1 = s1 + readf32(WF, wB) * readf32(inpBuf, iB)
        s2 = s2 + readf32(WF, wB + 4) * readf32(inpBuf, iB + 4)
        s3 = s3 + readf32(WF, wB + 8) * readf32(inpBuf, iB + 8)
        s4 = s4 + readf32(WF, wB + 12) * readf32(inpBuf, iB + 12)
        wB = wB + 16
        iB = iB + 16
        i = i + 4
    end
    local total = s1 + s2 + s3 + s4
    while i < len do
        total = total + readf32(WF, wB) * readf32(inpBuf, iB)
        wB = wB + 4
        iB = iB + 4
        i = i + 1
    end
    return total
end

local function conv3x3(inpBuf, spec, outBuf, relu, active)
    local cin, cout = spec.cin, spec.cout
    local wBase0 = spec.wOff * 4
    local perOcBytes = cin * 36
    for oc = 0, cout - 1 do
        local wOc = wBase0 + oc * perOcBytes
        local ob = oc * 256
        local scale, bias = spec.scale[oc + 1], spec.bias[oc + 1]
        for sq = 0, 63 do
            local acc = 0
            local taps = TAPS[sq + 1]
            if active then
                for ai = 1, #active do
                    local ic = active[ai]
                    local ib = ic * 256 + sq * 4
                    local wic = wOc + ic * 36
                    for ti = 1, #taps do
                        local t = taps[ti]
                        acc = acc + readf32(inpBuf, ib + t[1] * 4) * readf32(WF, wic + (t[2] - 1) * 4)
                    end
                end
            else
                for ti = 1, #taps do
                    local t = taps[ti]
                    local srcB = (sq + t[1]) * 4
                    local wOff = wOc + (t[2] - 1) * 4
                    local s1, s2, s3, s4 = 0, 0, 0, 0
                    local limit = cin - (cin % 4)
                    local ic = 0
                    while ic < limit do
                        s1 = s1 + readf32(WF, wOff) * readf32(inpBuf, srcB + ic * 256)
                        s2 = s2 + readf32(WF, wOff + 36) * readf32(inpBuf, srcB + (ic + 1) * 256)
                        s3 = s3 + readf32(WF, wOff + 72) * readf32(inpBuf, srcB + (ic + 2) * 256)
                        s4 = s4 + readf32(WF, wOff + 108) * readf32(inpBuf, srcB + (ic + 3) * 256)
                        wOff = wOff + 144
                        ic = ic + 4
                    end
                    acc = acc + s1 + s2 + s3 + s4
                    while ic < cin do
                        acc = acc + readf32(WF, wOff) * readf32(inpBuf, srcB + ic * 256)
                        wOff = wOff + 36
                        ic = ic + 1
                    end
                end
            end
            local v = acc * scale + bias
            if relu and v < 0 then v = 0 end
            writef32(outBuf, ob + sq * 4, v)
        end
    end
end

local function conv1x1(inpBuf, spec, outBuf, relu)
    local cin, cout = spec.cin, spec.cout
    local wBase0 = spec.wOff * 4
    for oc = 0, cout - 1 do
        local wOc = wBase0 + oc * cin * 4
        local ob = oc * 256
        local scale, bias = spec.scale[oc + 1], spec.bias[oc + 1]
        for sq = 0, 63 do
            local srcB = sq * 4
            local s1, s2, s3, s4 = 0, 0, 0, 0
            local limit = cin - (cin % 4)
            local ic = 0
            local wOff = wOc
            while ic < limit do
                s1 = s1 + readf32(WF, wOff) * readf32(inpBuf, srcB + ic * 256)
                s2 = s2 + readf32(WF, wOff + 4) * readf32(inpBuf, srcB + (ic + 1) * 256)
                s3 = s3 + readf32(WF, wOff + 8) * readf32(inpBuf, srcB + (ic + 2) * 256)
                s4 = s4 + readf32(WF, wOff + 12) * readf32(inpBuf, srcB + (ic + 3) * 256)
                wOff = wOff + 16
                ic = ic + 4
            end
            local acc = s1 + s2 + s3 + s4
            while ic < cin do
                acc = acc + readf32(WF, wOff) * readf32(inpBuf, srcB + ic * 256)
                wOff = wOff + 4
                ic = ic + 1
            end
            local v = acc * scale + bias
            if relu and v < 0 then v = 0 end
            writef32(outBuf, ob + sq * 4, v)
        end
    end
end

local function residualBlock(blk)
    -- trunk currently in bufA; leaves result in bufA (conv1 A->B, conv2 B->C, SE+skip C+A->A)
    conv3x3(bufA, Conv.res1[blk], bufB, true, nil)
    yieldFrame()
    conv3x3(bufB, Conv.res2[blk], bufC, false, nil)
    yieldFrame()
    local se = SE[blk]
    for c = 0, 63 do
        local acc, base = 0, c * 256
        for sq = 0, 63 do
            acc = acc + readf32(bufC, base + sq * 4)
        end
        writef32(pooledBuf, c * 4, acc / 64)
    end
    for j = 0, 7 do
        local v = dot(se.w1 + j * 64, pooledBuf, 0, 64) + readf32(WF, (se.b1 + j) * 4)
        writef32(hidBuf, j * 4, v > 0 and v or 0)
    end
    for m = 0, 127 do
        writef32(excBuf, m * 4, dot(se.w2 + m * 8, hidBuf, 0, 8) + readf32(WF, (se.b2 + m) * 4))
    end
    for c = 0, 63 do
        local g = 1 / (1 + math.exp(-readf32(excBuf, c * 4)))
        local beta, base = readf32(excBuf, (64 + c) * 4), c * 256
        for sq = 0, 63 do
            local off = base + sq * 4
            local v = readf32(bufA, off) + g * readf32(bufC, off) + beta
            writef32(bufA, off, v > 0 and v or 0)
        end
    end
end

----------------------------------------------------------------------
-- FEN parsing + lc0 classical 112-plane encoding (into inBuf)
----------------------------------------------------------------------
local PIECE_IDX = { p = 0, n = 1, b = 2, r = 3, q = 4, k = 5 }

local function isWhite(code) return code >= 65 and code <= 90 end

local function parseFen(fen)
    local f = {}
    for word in string.gmatch(fen, "%S+") do f[#f + 1] = word end
    local board = {}
    for i = 1, 64 do board[i] = false end
    local rank = 7
    for row in string.gmatch(f[1], "[^/]+") do
        local file = 0
        for i = 1, #row do
            local ch = string.sub(row, i, i)
            local code = string.byte(ch)
            if code >= 49 and code <= 56 then
                file = file + (code - 48)
            else
                board[file + 8 * rank + 1] = ch
                file = file + 1
            end
        end
        rank = rank - 1
    end
    local epFile, epRank = -1, -1
    if f[4] and f[4] ~= "-" then
        epFile = string.byte(f[4], 1) - 97
        epRank = string.byte(f[4], 2) - 49
    end
    return {
        board = board,
        stmWhite = (f[2] ~= "b"),
        castling = f[3] or "-",
        epFile = epFile, epRank = epRank,
        half = tonumber(f[5]) or 0,
    }
end

local START = parseFen("rnbqkbnr/pppppppp/8/8/8/8/PPPPPPPP/RNBQKBNR w KQkq - 0 1")
local function isStartpos(board)
    for i = 1, 64 do if board[i] ~= START.board[i] then return false end end
    return true
end

local function frameBoard(board, ownerWhite)
    local fr = {}
    for i = 1, 64 do fr[i] = false end
    for sq = 0, 63 do
        local pc = board[sq + 1]
        if pc then
            local f, r = sq % 8, math.floor(sq / 8)
            fr[f + 8 * (ownerWhite and r or (7 - r)) + 1] = pc
        end
    end
    return fr
end

local function putSlice(basePlane, frame, ownerWhite)
    for sq = 0, 63 do
        local pc = frame[sq + 1]
        if pc then
            local ours = (isWhite(string.byte(pc)) == ownerWhite)
            local p = PIECE_IDX[string.lower(pc)] + (ours and 0 or 6)
            writef32(inBuf, ((basePlane + p) * 64 + sq) * 4, 1)
        end
    end
end

local function boardSig(p)
    local parts = {}
    for i = 1, 64 do parts[i] = p.board[i] or "." end
    return table.concat(parts) .. (p.stmWhite and "w" or "b") .. p.castling
end

local function encode(fen, historyFens)
    local cur = parseFen(fen)
    buffer.fill(inBuf, 0, 0, buffer.len(inBuf))
    local slices = { { p = cur, fill = false } }
    local hist = {}
    if historyFens then
        for i = 1, #historyFens do hist[i] = parseFen(historyFens[i]) end
    end
    for i = 1, 7 do
        if hist[i] then
            slices[i + 1] = { p = hist[i], fill = false }
        else
            local oldest = hist[#hist] or cur
            if isStartpos(oldest.board) then
                slices[i + 1] = false
            else
                slices[i + 1] = { p = oldest, fill = true }
            end
        end
    end
    local reps = {}
    for i = 1, #slices do
        local s = slices[i]
        if s and not s.fill then
            local sig, rep = boardSig(s.p), 0
            for j = i + 1, #slices do
                local o = slices[j]
                if o and not o.fill and boardSig(o.p) == sig then rep = 1 break end
            end
            reps[i] = rep
        end
    end
    local oldestRep = 0
    for i = #slices, 1, -1 do
        if slices[i] and not slices[i].fill then oldestRep = reps[i] or 0 break end
    end
    for i = 1, 8 do
        local s = slices[i]
        if s then
            local frame = frameBoard(s.p.board, cur.stmWhite)
            if s.fill and s.p.epFile >= 0 then
                local pusherWhite = not s.p.stmWhite
                local rfrom, rto
                if pusherWhite == cur.stmWhite then rfrom, rto = 3, 1 else rfrom, rto = 4, 6 end
                local fromIdx = s.p.epFile + 8 * rfrom + 1
                local pawn = frame[fromIdx]
                if pawn and string.lower(pawn) == "p"
                    and (isWhite(string.byte(pawn)) == pusherWhite) then
                    frame[fromIdx] = false
                    frame[s.p.epFile + 8 * rto + 1] = pawn
                end
            end
            putSlice((i - 1) * 13, frame, cur.stmWhite)
            local rep = s.fill and oldestRep or (reps[i] or 0)
            if rep == 1 then
                local base = ((i - 1) * 13 + 12) * 256
                for sq = 0, 63 do writef32(inBuf, base + sq * 4, 1) end
            end
        end
    end
    local function setPlane(p, v)
        local base = p * 256
        for sq = 0, 63 do writef32(inBuf, base + sq * 4, v) end
    end
    local function right(ch) return string.find(cur.castling, ch, 1, true) ~= nil end
    setPlane(104, (cur.stmWhite and right("Q") or right("q")) and 1 or 0)
    setPlane(105, (cur.stmWhite and right("K") or right("k")) and 1 or 0)
    setPlane(106, (cur.stmWhite and right("q") or right("Q")) and 1 or 0)
    setPlane(107, (cur.stmWhite and right("k") or right("K")) and 1 or 0)
    setPlane(108, cur.stmWhite and 0 or 1)
    setPlane(109, cur.half)
    setPlane(110, 0)
    setPlane(111, 1)
    local active = {}
    for p = 0, 111 do
        local base = p * 256
        for sq = 0, 63 do
            if readf32(inBuf, base + sq * 4) ~= 0 then active[#active + 1] = p break end
        end
    end
    return active
end

----------------------------------------------------------------------
-- move generation + policy scoring
----------------------------------------------------------------------
local KNIGHT_OFF = { {1,2},{2,1},{2,-1},{1,-2},{-1,-2},{-2,-1},{-2,1},{-1,2} }
local KING_OFF = { {0,1},{1,1},{1,0},{1,-1},{0,-1},{-1,-1},{-1,0},{-1,1} }
local DIAG = { {1,1},{1,-1},{-1,1},{-1,-1} }
local STRAIGHT = { {0,1},{0,-1},{1,0},{-1,0} }
local QDIR = { {0,1},{1,1},{1,0},{1,-1},{0,-1},{-1,-1},{-1,0},{-1,1} }

local function sqOf(f, r) return f + 8 * r end
local function onBoard(f, r) return f >= 0 and f < 8 and r >= 0 and r < 8 end

local function isAttacked(board, sq, byWhite)
    local f, r = sq % 8, math.floor(sq / 8)
    local pr = byWhite and (r - 1) or (r + 1)
    if pr >= 0 and pr < 8 then
        for _, df in ipairs({ -1, 1 }) do
            local ff = f + df
            if ff >= 0 and ff < 8 then
                local pc = board[sqOf(ff, pr) + 1]
                if pc and string.lower(pc) == "p" and (isWhite(string.byte(pc)) == byWhite) then
                    return true
                end
            end
        end
    end
    for _, o in ipairs(KNIGHT_OFF) do
        local ff, rr = f + o[1], r + o[2]
        if onBoard(ff, rr) then
            local pc = board[sqOf(ff, rr) + 1]
            if pc and string.lower(pc) == "n" and (isWhite(string.byte(pc)) == byWhite) then return true end
        end
    end
    for _, o in ipairs(KING_OFF) do
        local ff, rr = f + o[1], r + o[2]
        if onBoard(ff, rr) then
            local pc = board[sqOf(ff, rr) + 1]
            if pc and string.lower(pc) == "k" and (isWhite(string.byte(pc)) == byWhite) then return true end
        end
    end
    local function ray(dirs, kinds)
        for _, d in ipairs(dirs) do
            local ff, rr = f + d[1], r + d[2]
            while onBoard(ff, rr) do
                local pc = board[sqOf(ff, rr) + 1]
                if pc then
                    if isWhite(string.byte(pc)) == byWhite
                        and string.find(kinds, string.lower(pc), 1, true) then
                        return true
                    end
                    break
                end
                ff, rr = ff + d[1], rr + d[2]
            end
        end
        return false
    end
    return ray(DIAG, "bq") or ray(STRAIGHT, "rq")
end

local function generatePseudo(p)
    local board, stmWhite, castling = p.board, p.stmWhite, p.castling
    local moves = {}
    local function add(from, to, promo, flags)
        moves[#moves + 1] = { from = from, to = to, promo = promo, flags = flags or "" }
    end
    local function own(pc) return pc and (isWhite(string.byte(pc)) == stmWhite) end
    local function enemy(pc) return pc and (isWhite(string.byte(pc)) ~= stmWhite) end
    for sq = 0, 63 do
        local pc = board[sq + 1]
        if pc and own(pc) then
            local f, r = sq % 8, math.floor(sq / 8)
            local kind = string.lower(pc)
            if kind == "p" then
                local dir = stmWhite and 1 or -1
                local startRank = stmWhite and 1 or 6
                local promoRank = stmWhite and 7 or 0
                local function pawnTo(to, isEp)
                    local tr = math.floor(to / 8)
                    if tr == promoRank then
                        for _, pr in ipairs({ "q", "r", "b", "n" }) do add(sq, to, pr) end
                    else
                        add(sq, to, nil, isEp and "e" or "")
                    end
                end
                if onBoard(f, r + dir) and not board[sqOf(f, r + dir) + 1] then
                    pawnTo(sqOf(f, r + dir), false)
                    if r == startRank and not board[sqOf(f, r + 2 * dir) + 1] then
                        add(sq, sqOf(f, r + 2 * dir))
                    end
                end
                for _, df in ipairs({ -1, 1 }) do
                    local ff, rr = f + df, r + dir
                    if onBoard(ff, rr) then
                        local to = sqOf(ff, rr)
                        local tp = board[to + 1]
                        if enemy(tp) and string.lower(tp) ~= "k" then
                            pawnTo(to, false)
                        elseif not tp and p.epFile == ff and p.epRank == rr then
                            pawnTo(to, true)
                        end
                    end
                end
            elseif kind == "n" or kind == "k" then
                local offs = kind == "n" and KNIGHT_OFF or KING_OFF
                for _, o in ipairs(offs) do
                    local ff, rr = f + o[1], r + o[2]
                    if onBoard(ff, rr) then
                        local tp = board[sqOf(ff, rr) + 1]
                        if not own(tp) and not (tp and string.lower(tp) == "k") then
                            add(sq, sqOf(ff, rr))
                        end
                    end
                end
            else
                local dirs = {}
                if kind == "b" or kind == "q" then for _, d in ipairs(DIAG) do dirs[#dirs + 1] = d end end
                if kind == "r" or kind == "q" then for _, d in ipairs(STRAIGHT) do dirs[#dirs + 1] = d end end
                for _, d in ipairs(dirs) do
                    local ff, rr = f + d[1], r + d[2]
                    while onBoard(ff, rr) do
                        local tp = board[sqOf(ff, rr) + 1]
                        if own(tp) then break end
                        if tp and string.lower(tp) == "k" then break end
                        add(sq, sqOf(ff, rr))
                        if tp then break end
                        ff, rr = ff + d[1], rr + d[2]
                    end
                end
            end
        end
    end
    local home = stmWhite and 0 or 7
    local kFrom = sqOf(4, home)
    local function castle(kside)
        local rookFile = kside and 7 or 0
        local rookSq = sqOf(rookFile, home)
        local rookPc = board[rookSq + 1]
        local kingPc = board[kFrom + 1]
        if not (kingPc and string.lower(kingPc) == "k" and own(kingPc)) then return end
        if not (rookPc and string.lower(rookPc) == "r" and own(rookPc)) then return end
        local between = kside and { 5, 6 } or { 3, 2, 1 }
        for _, f in ipairs(between) do
            if board[sqOf(f, home) + 1] then return end
        end
        local safe = kside and { 4, 5, 6 } or { 4, 3, 2 }
        for _, f in ipairs(safe) do
            if isAttacked(board, sqOf(f, home), not stmWhite) then return end
        end
        add(kFrom, sqOf(kside and 6 or 2, home), nil, kside and "K" or "Q")
    end
    local function hasRight(ch) return string.find(castling, ch, 1, true) ~= nil end
    if stmWhite then
        if hasRight("K") then castle(true) end
        if hasRight("Q") then castle(false) end
    else
        if hasRight("k") then castle(true) end
        if hasRight("q") then castle(false) end
    end
    return moves
end

local function applyMove(board, mv, stmWhite)
    local nb = {}
    for i = 1, 64 do nb[i] = board[i] end
    local pc = nb[mv.from + 1]
    nb[mv.from + 1] = false
    if string.find(mv.flags, "e", 1, true) then
        local capSq = sqOf(mv.to % 8, math.floor(mv.from / 8))
        nb[capSq + 1] = false
    end
    if mv.promo then
        pc = stmWhite and string.upper(mv.promo) or mv.promo
    end
    nb[mv.to + 1] = pc
    if string.find(mv.flags, "K", 1, true) or string.find(mv.flags, "Q", 1, true) then
        local home = math.floor(mv.from / 8)
        local rookFrom = (mv.flags == "K") and sqOf(7, home) or sqOf(0, home)
        local rookTo = (mv.flags == "K") and sqOf(5, home) or sqOf(3, home)
        nb[rookTo + 1] = nb[rookFrom + 1]
        nb[rookFrom + 1] = false
    end
    return nb
end

local function legalMoves(p)
    local out = {}
    local kingSq = nil
    for sq = 0, 63 do
        local pc = p.board[sq + 1]
        if pc and string.lower(pc) == "k" and (isWhite(string.byte(pc)) == p.stmWhite) then
            kingSq = sq break
        end
    end
    for _, mv in ipairs(generatePseudo(p)) do
        local nb = applyMove(p.board, mv, p.stmWhite)
        local ksq = kingSq
        if string.lower(nb[mv.from + 1] or "") == "k" then ksq = mv.from end
        if string.lower(nb[mv.to + 1] or "") == "k" then ksq = mv.to end
        if ksq and not isAttacked(nb, ksq, not p.stmWhite) then
            out[#out + 1] = mv
        end
    end
    return out, kingSq
end

local function sign(x) return (x > 0 and 1) or (x < 0 and -1) or 0 end

local function moveScore(mv, stmWhite)
    local function canon(sq)
        local f, r = sq % 8, math.floor(sq / 8)
        return f, (stmWhite and r or (7 - r))
    end
    local ff, fr = canon(mv.from)
    local tf, tr = canon(mv.to)
    local dx, dy = tf - ff, tr - fr
    local plane
    if mv.promo then
        if mv.promo == "n" then
            local di
            for i, d in ipairs(QDIR) do
                if d[1] == sign(dx) and d[2] == sign(dy) then di = i - 1 break end
            end
            plane = di * 7
        else
            local pdi = dx + 1
            local ppi = ({ r = 0, b = 1, q = 2 })[mv.promo]
            plane = 64 + pdi * 3 + ppi
        end
    else
        local isKnight = false
        for _, o in ipairs(KNIGHT_OFF) do
            if o[1] == dx and o[2] == dy then isKnight = true break end
        end
        if isKnight then
            local di
            for i, o in ipairs(KNIGHT_OFF) do
                if o[1] == dx and o[2] == dy then di = i - 1 break end
            end
            plane = 56 + di
        else
            local di
            for i, d in ipairs(QDIR) do
                if d[1] == sign(dx) and d[2] == sign(dy) then di = i - 1 break end
            end
            local steps = math.max(math.abs(dx), math.abs(dy))
            plane = di * 7 + (steps - 1)
        end
    end
    return readf32(polBuf, (plane * 64 + ff + 8 * fr) * 4)
end

local function sqName(sq)
    local f, r = sq % 8, math.floor(sq / 8)
    return string.char(97 + f) .. tostring(r + 1)
end

local function moveUci(mv)
    return sqName(mv.from) .. sqName(mv.to) .. (mv.promo or "")
end

----------------------------------------------------------------------
-- board translator: your squares -> FEN placement
----------------------------------------------------------------------
local PIECE_FROM_CHAR = { p = "P", n = "N", b = "B", r = "R", q = "Q", k = "K" }
local PIECE_BY_NUMBER = { "P", "N", "B", "R", "Q", "K" }

local function pieceFromLetter(ch, forceWhite)
    local up = PIECE_FROM_CHAR[string.lower(ch)]
    if not up then return false end
    local white = forceWhite
    if white == nil then
        local code = string.byte(ch)
        white = (code >= 65 and code <= 90)
    end
    return white and up or string.lower(up)
end

local function parsePieceCell(v)
    if v == nil or v == false then return false end
    local tv = type(v)
    if tv == "number" then
        if v == 0 then return false end
        local up = PIECE_BY_NUMBER[math.floor(math.abs(v))]
        if not up then return false end
        return v < 0 and string.lower(up) or up
    end
    if tv == "table" then
        local name = v.Name or v.name or v.Piece or v.piece or v.Type or v.type
        if type(name) == "string" then return parsePieceCell(name) end
        return false
    end
    if tv == "userdata" then
        if typeof and typeof(v) == "Instance" then
            local pc = parsePieceCell(v.Name)
            if pc and v.GetAttribute then
                for _, key in ipairs({ "Color", "color", "Team", "team", "Owner", "owner" }) do
                    local a = v:GetAttribute(key)
                    if type(a) == "string" then
                        local la = string.lower(a)
                        if string.find(la, "white", 1, true) then return string.upper(pc) end
                        if string.find(la, "black", 1, true) then return string.lower(pc) end
                    end
                end
                local w = v:GetAttribute("IsWhite")
                if w == nil then w = v:GetAttribute("White") end
                if type(w) == "boolean" then
                    return w and string.upper(pc) or string.lower(pc)
                end
            end
            return pc or false
        end
        return false
    end
    if tv ~= "string" then return false end
    local s = string.gsub(v, "^%s+", "")
    s = string.gsub(s, "%s+$", "")
    if s == "" or s == "0" or s == "." or s == "-" then return false end
    local lower = string.lower(s)
    if lower == "empty" or lower == "none" or lower == "nil" then return false end
    local hasWhite = string.find(lower, "white", 1, true) ~= nil
    local hasBlack = string.find(lower, "black", 1, true) ~= nil
    local wordMap = { { "pawn", "P" }, { "knight", "N" }, { "bishop", "B" },
        { "rook", "R" }, { "queen", "Q" }, { "king", "K" } }
    for _, wm in ipairs(wordMap) do
        if string.find(lower, wm[1], 1, true) then
            if hasWhite then return wm[2] end
            if hasBlack then return string.lower(wm[2]) end
            return wm[2]
        end
    end
    local c1, c2 = string.sub(s, 1, 1), string.sub(s, 2, 2)
    if (c1 == "w" or c1 == "W" or c1 == "b" or c1 == "B") and c2 ~= "" then
        local up2 = PIECE_FROM_CHAR[string.lower(c2)]
        local c2code = string.byte(c2)
        if up2 and c2code >= 65 and c2code <= 90 then
            local white = (c1 == "w" or c1 == "W")
            return white and up2 or string.lower(up2)
        end
    end
    return pieceFromLetter(c1)
end

local function squaresToBoard(squares)
    local board = {}
    for i = 1, 64 do board[i] = false end
    local firstKey = next(squares)
    local isMap = (type(firstKey) == "string")
    for rowTop = 0, 7 do
        local rankAbs = 7 - rowTop
        for file = 0, 7 do
            local v
            if isMap then
                local key = string.char(97 + file) .. tostring(rankAbs + 1)
                v = squares[key]
                if v == nil then v = squares[string.upper(key)] end
            else
                v = squares[rowTop * 8 + file + 1]
            end
            board[file + 8 * rankAbs + 1] = parsePieceCell(v)
        end
    end
    return board
end

local function inferCastling(board)
    local function pcAt(f, r) return board[f + 8 * r + 1] end
    local c = ""
    if pcAt(4, 0) == "K" and pcAt(7, 0) == "R" then c = c .. "K" end
    if pcAt(4, 0) == "K" and pcAt(0, 0) == "R" then c = c .. "Q" end
    if pcAt(4, 7) == "k" and pcAt(7, 7) == "r" then c = c .. "k" end
    if pcAt(4, 7) == "k" and pcAt(0, 7) == "r" then c = c .. "q" end
    return c ~= "" and c or "-"
end

local function boardToFen(squares, opts)
    opts = opts or {}
    local board = squaresToBoard(squares)
    local stmWhite = true
    if opts.stmWhite ~= nil then
        stmWhite = opts.stmWhite and true or false
    elseif opts.stm ~= nil then
        stmWhite = (opts.stm == "w" or opts.stm == "white" or opts.stm == true)
    elseif opts.sideToMove ~= nil then
        local s = opts.sideToMove
        stmWhite = (s == "w" or s == "white" or s == true)
    end
    local castling = opts.castling
    if castling == nil then castling = inferCastling(board) end
    if castling == "" then castling = "-" end
    local ep = opts.ep or opts.enPassant or "-"
    if type(ep) == "number" then
        if ep >= 0 and ep <= 63 then
            ep = string.char(97 + (ep % 8)) .. tostring(math.floor(ep / 8) + 1)
        else
            ep = "-"
        end
    end
    local half = opts.half or opts.halfmove or 0
    local full = opts.fullmove or opts.full or 1
    local rows = {}
    for rank = 7, 0, -1 do
        local row, empties = "", 0
        for file = 0, 7 do
            local pc = board[file + 8 * rank + 1]
            if pc then
                if empties > 0 then row = row .. tostring(empties) empties = 0 end
                row = row .. pc
            else
                empties = empties + 1
            end
        end
        if empties > 0 then row = row .. tostring(empties) end
        rows[#rows + 1] = row
    end
    return table.concat(rows, "/") .. " " .. (stmWhite and "w" or "b") .. " "
        .. castling .. " " .. ep .. " " .. tostring(half) .. " " .. tostring(full)
end

----------------------------------------------------------------------
-- public API
----------------------------------------------------------------------
local Maia = {}

function Maia.Infer(inputArg, second, third)
    local fen, historyFens
    if type(inputArg) == "table" then
        local opts, hist
        if type(second) == "table"
            and (second.stmWhite ~= nil or second.stm ~= nil
                or second.sideToMove ~= nil or second.castling ~= nil) then
            opts, hist = second, third
        else
            hist = second
        end
        fen = boardToFen(inputArg, opts)
        historyFens = {}
        if hist then
            local curStm = parseFen(fen).stmWhite
            for i = 1, #hist do
                local h = hist[i]
                if type(h) == "string" then
                    historyFens[i] = h
                elseif type(h) == "table" then
                    local hOpts = { stmWhite = (i % 2 == 1) and (not curStm) or curStm }
                    historyFens[i] = boardToFen(h, hOpts)
                end
            end
        end
    else
        fen = inputArg
        historyFens = second
    end
    local parsed = parseFen(fen)
    local active = encode(fen, historyFens)

    conv3x3(inBuf, Conv.input, bufA, true, active)
    yieldFrame()
    for blk = 0, 5 do
        residualBlock(blk)
        yieldFrame()
    end
    conv3x3(bufA, Conv.policy1, bufB, true, nil)
    yieldFrame()
    conv3x3(bufB, Conv.policy, polBuf, false, nil)
    yieldFrame()

    conv1x1(bufA, Conv.value, valBuf, true)
    yieldFrame()
    local logits = zeros(3)
    for v = 0, 127 do
        local val = dot(FC1W + v * 2048, valBuf, 0, 2048) + readf32(WF, (FC1B + v) * 4)
        writef32(hvBuf, v * 4, val > 0 and val or 0)
    end
    for m = 0, 2 do
        logits[m + 1] = dot(FC2W + m * 128, hvBuf, 0, 128) + readf32(WF, (FC2B + m) * 4)
    end
    local mx = math.max(logits[1], logits[2], logits[3])
    local exps = { math.exp(logits[1] - mx), math.exp(logits[2] - mx), math.exp(logits[3] - mx) }
    local sumE = exps[1] + exps[2] + exps[3]
    local wdl = { win = exps[1] / sumE, draw = exps[2] / sumE, loss = exps[3] / sumE }

    local moves, kingSq = legalMoves(parsed)
    local scored = {}
    for _, mv in ipairs(moves) do
        scored[#scored + 1] = { move = moveUci(mv), score = moveScore(mv, parsed.stmWhite) }
    end
    table.sort(scored, function(a, b) return a.score > b.score end)
    local top = {}
    for i = 1, math.min(5, #scored) do top[i] = scored[i] end

    local result = {
        fen = fen,
        wdl = wdl,
        topMoves = top,
        legalMoveCount = #moves,
        bestMove = nil,
        status = nil,
    }
    if #scored > 0 then
        result.bestMove = scored[1].move
        result.status = "ok"
    else
        result.status = (kingSq and isAttacked(parsed.board, kingSq, not parsed.stmWhite))
            and "checkmate" or "stalemate"
    end
    return result
end

Maia.BoardToFen = boardToFen

function Maia.InferBoard(squares, opts, historyBoards)
    return Maia.Infer(squares, opts, historyBoards)
end

function Maia.BestMove(...)
    return Maia.Infer(...).bestMove
end

if getgenv then getgenv().MaiaInfer = Maia end
return Maia
