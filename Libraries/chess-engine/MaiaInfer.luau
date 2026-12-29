--!native
-- MaiaInfer.luau (Roblox UNC / Luau)
-- Fetches the storage-only Maia weights module from GitHub, runs the full
-- LeelaChessZero/Maia forward pass in plain Luau, and reports the best move.
--
-- Usage:
--   local Maia = loadstring(readfile("MaiaInfer.luau"))()   -- or however you load it
--   local r = Maia.Infer("rnbqkbnr/pppppppp/8/8/4P3/8/PPPP1PPP/RNBQKBNR b KQkq - 0 1")
--   --> r.bestMove (UCI, e.g. "e7e5"), r.wdl {win,draw,loss}, r.topMoves
-- Or feed your own board (see BoardToFen/InferBoard below): pass a table of
-- 64 cells in order a8,b8,...,h8,a7,...,h1 (or a map keyed by square name),
-- each cell 0/false for empty, or a piece code like "Nc3" / "pe5" / "Q"
-- (uppercase = White, lowercase = Black, trailing square text is ignored):
--   local r = Maia.InferBoard(myBoard, { stm = "b" })  -- stm optional, default "w"
-- Works for either side to move (White or Black), from the FEN stm field.
-- Optionally pass history FENs (previous positions, most recent first):
--   Maia.Infer(fen, {fenOnePlyAgo, fenTwoPliesAgo, ...})
-- Without history it synthesizes them the way lc0 does from a bare FEN
-- (history-fill=fen_only: repeat the position, startpos stays zero-filled).
--
-- Set CONFIG.RunOnLoad = false to use this purely as a module.

local CONFIG = {
    Url = "https://raw.githubusercontent.com/someoneuk/Warehouse/refs/heads/main/Libraries/chess-engine/maia.luau",
    Fen = "rnbqkbnr/pppppppp/8/8/8/8/PPPPPPPP/RNBQKBNR w KQkq - 0 1",
    HistoryFens = nil, -- e.g. { ".... b KQkq - 1 1", ".... w KQkq - 0 1" } most recent first
    RunOnLoad = true,
}

local taskLib = task -- nil outside Roblox; used only to yield between blocks

----------------------------------------------------------------------
-- fetch + decode weights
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

local function zeros(n)
    local t = {}
    for i = 1, n do t[i] = 0 end
    return t
end

local Data = fetchMaiaData()
local rawBytes = decodeBase64(Data.WeightsBase64)
assert(#rawBytes == Data.TotalParams, "MaiaInfer: decoded size mismatch")

-- WF: dequantized float weights, flat, 1-based (WF index = flattened offset + 1)
local WF = zeros(Data.TotalParams)
local Lpos = {} -- tensor name -> 1-based start index in WF
for _, layer in ipairs(Data.Layers) do
    Lpos[layer.name] = layer.offset + 1
    local base = layer.offset
    local scale, zp = layer.scale, layer.zeroPoint
    for j = 0, layer.numel - 1 do
        local byte = string.byte(rawBytes, base + j + 1)
        local q = byte >= 128 and (byte - 256) or byte
        WF[base + j + 1] = (q - zp) * scale
    end
end
rawBytes = nil

-- Fold batchnorm into conv weights (lc0 stored BN: bn_stddivs holds variance).
local function makeConv(prefix, cin, cout, k, hasBN)
    local wStart = Lpos[prefix .. ".weights"]
    local perOut = cin * k * k
    local n = cout * perOut
    local fw, bias = zeros(n), zeros(cout)
    if hasBN then
        local ms = Lpos[prefix .. ".bn_means"]
        local vs = Lpos[prefix .. ".bn_stddivs"]
        local gs = Lpos[prefix .. ".bn_gammas"]
        local bs = Lpos[prefix .. ".bn_betas"]
        for oc = 0, cout - 1 do
            local scale = WF[gs + oc] / math.sqrt(WF[vs + oc] + 1e-5)
            bias[oc + 1] = WF[bs + oc] - WF[ms + oc] * scale
            local base = oc * perOut
            for j = 0, perOut - 1 do
                fw[base + j + 1] = WF[wStart + base + j] * scale
            end
        end
    else
        local bs = Lpos[prefix .. ".biases"]
        for j = 1, n do fw[j] = WF[wStart + j - 1] end
        for oc = 1, cout do bias[oc] = WF[bs + oc - 1] end
    end
    return { w = fw, b = bias }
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

local SE, FC1W, FC1B, FC2W, FC2B = {}, nil, nil, nil, nil
for blk = 0, 5 do
    local p = "residual." .. blk .. ".se."
    SE[blk] = { w1 = Lpos[p .. "w1"], b1 = Lpos[p .. "b1"], w2 = Lpos[p .. "w2"], b2 = Lpos[p .. "b2"] }
end
FC1W, FC1B = Lpos["ip1_val_w"], Lpos["ip1_val_b"]
FC2W, FC2B = Lpos["ip2_val_w"], Lpos["ip2_val_b"]

print("[MaiaInfer] weights loaded: " .. Data.TotalParams .. " params, "
    .. Data.TensorCount .. " tensors")

----------------------------------------------------------------------
-- forward pass. Activations: flat arrays, index = channel*64 + sq + 1,
-- sq = file + 8*rank (from side-to-move perspective).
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

local function conv3x3(inp, cin, conv, cout, relu, active)
    local w, bias = conv.w, conv.b
    local out = zeros(cout * 64)
    for oc = 0, cout - 1 do
        local wb, ob, b = oc * cin * 9, oc * 64, bias[oc + 1]
        for sq = 0, 63 do
            local acc = b
            local taps = TAPS[sq + 1]
            if active then
                for ai = 1, #active do
                    local ic = active[ai]
                    local ib, wic = ic * 64, wb + ic * 9
                    for ti = 1, #taps do
                        local t = taps[ti]
                        acc = acc + inp[ib + sq + t[1] + 1] * w[wic + t[2]]
                    end
                end
            else
                for ti = 1, #taps do
                    local t = taps[ti]
                    local src, kk = sq + t[1], t[2]
                    for ic = 0, cin - 1 do
                        acc = acc + inp[ic * 64 + src + 1] * w[wb + ic * 9 + kk]
                    end
                end
            end
            if relu and acc < 0 then acc = 0 end
            out[ob + sq + 1] = acc
        end
    end
    return out
end

local function conv1x1(inp, cin, conv, cout, relu)
    local w, bias = conv.w, conv.b
    local out = zeros(cout * 64)
    for oc = 0, cout - 1 do
        local wb, ob, b = oc * cin, oc * 64, bias[oc + 1]
        for sq = 0, 63 do
            local acc = b
            for ic = 0, cin - 1 do
                acc = acc + inp[ic * 64 + sq + 1] * w[wb + ic + 1]
            end
            if relu and acc < 0 then acc = 0 end
            out[ob + sq + 1] = acc
        end
    end
    return out
end

local function residualBlock(inp, blk)
    local h = conv3x3(inp, 64, Conv.res1[blk], 64, true)
    h = conv3x3(h, 64, Conv.res2[blk], 64, false) -- no activation; SE path
    local se = SE[blk]
    -- squeeze: global average pool
    local pooled = zeros(64)
    for c = 0, 63 do
        local acc, base = 0, c * 64
        for sq = 1, 64 do acc = acc + h[base + sq] end
        pooled[c + 1] = acc / 64
    end
    -- fc1 64->8, relu
    local hid = zeros(8)
    for j = 0, 7 do
        local acc, wb = WF[se.b1 + j], se.w1 + j * 64
        for i = 0, 63 do acc = acc + WF[wb + i] * pooled[i + 1] end
        hid[j + 1] = acc > 0 and acc or 0
    end
    -- fc2 8->128; first 64 = gamma (sigmoid), next 64 = beta
    local exc = zeros(128)
    for m = 0, 127 do
        local acc, wb = WF[se.b2 + m], se.w2 + m * 8
        for j = 0, 7 do acc = acc + WF[wb + j] * hid[j + 1] end
        exc[m + 1] = acc
    end
    -- out = relu(skip + sigmoid(gamma)*x + beta)
    local out = zeros(64 * 64)
    for c = 0, 63 do
        local g = 1 / (1 + math.exp(-exc[c + 1]))
        local beta, base = exc[64 + c + 1], c * 64
        for sq = 1, 64 do
            local v = inp[base + sq] + g * h[base + sq] + beta
            out[base + sq] = v > 0 and v or 0
        end
    end
    return out
end

----------------------------------------------------------------------
-- FEN parsing + lc0 classical 112-plane encoding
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

local function putSlice(x, basePlane, frame, ownerWhite)
    for sq = 0, 63 do
        local pc = frame[sq + 1]
        if pc then
            local ours = (isWhite(string.byte(pc)) == ownerWhite)
            local p = PIECE_IDX[string.lower(pc)] + (ours and 0 or 6)
            x[(basePlane + p) * 64 + sq + 1] = 1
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
    local x = zeros(112 * 64)
    -- collect slice descriptors: {parsed=..., isFill=bool}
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
                slices[i + 1] = false -- fen_only: startpos is not synthesized
            else
                slices[i + 1] = { p = oldest, fill = true }
            end
        end
    end
    -- repetition flags (real slices only): same sig reappears in older slices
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
                -- undo the double push in synthesized slices (lc0 legacy behaviour)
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
            putSlice(x, (i - 1) * 13, frame, cur.stmWhite)
            local rep = s.fill and oldestRep or (reps[i] or 0)
            if rep == 1 then
                local base = (i - 1) * 13 * 64 + 12 * 64
                for sq = 1, 64 do x[base + sq] = 1 end
            end
        end
    end
    -- aux planes 104..111
    local function setPlane(p, v)
        local base = p * 64
        for sq = 1, 64 do x[base + sq] = v end
    end
    local function right(ch) return string.find(cur.castling, ch, 1, true) ~= nil end
    setPlane(104, (cur.stmWhite and right("Q") or right("q")) and 1 or 0)
    setPlane(105, (cur.stmWhite and right("K") or right("k")) and 1 or 0)
    setPlane(106, (cur.stmWhite and right("q") or right("Q")) and 1 or 0)
    setPlane(107, (cur.stmWhite and right("k") or right("K")) and 1 or 0)
    setPlane(108, cur.stmWhite and 0 or 1) -- classical: black-to-move flag
    setPlane(109, cur.half)                -- rule50 (unnormalized, as lc0 feeds it)
    setPlane(110, 0)
    setPlane(111, 1)
    -- active input channels (for a faster input convolution)
    local active = {}
    for p = 0, 111 do
        local base = p * 64
        for sq = 1, 64 do
            if x[base + sq] ~= 0 then active[#active + 1] = p break end
        end
    end
    return x, active
end

----------------------------------------------------------------------
-- move generation + policy scoring
----------------------------------------------------------------------
local KNIGHT_OFF = { {1,2},{2,1},{2,-1},{1,-2},{-1,-2},{-2,-1},{-2,1},{-1,2} }
local KING_OFF = { {0,1},{1,1},{1,0},{1,-1},{0,-1},{-1,-1},{-1,0},{-1,1} }
local DIAG = { {1,1},{1,-1},{-1,1},{-1,-1} }
local STRAIGHT = { {0,1},{0,-1},{1,0},{-1,0} }
local QDIR = { {0,1},{1,1},{1,0},{1,-1},{0,-1},{-1,-1},{-1,0},{-1,1} } -- N,NE,E,SE,S,SW,W,NW

local function sqOf(f, r) return f + 8 * r end
local function onBoard(f, r) return f >= 0 and f < 8 and r >= 0 and r < 8 end

local function isAttacked(board, sq, byWhite)
    local f, r = sq % 8, math.floor(sq / 8)
    -- pawns: a white pawn attacks from one rank below the target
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
    -- castling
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

local function moveScore(pol, mv, stmWhite)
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
            -- knight promotion is encoded as a normal 1-step queen move
            local di
            for i, d in ipairs(QDIR) do
                if d[1] == sign(dx) and d[2] == sign(dy) then di = i - 1 break end
            end
            plane = di * 7
        else
            local pdi = dx + 1 -- -1->0 (NW), 0->1 (N), 1->2 (NE)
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
    return pol[plane * 64 + ff + 8 * fr + 1]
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
-- Input: array of 64 cells ordered a8,b8,...,h8,a7,...,h1 (index 1 = a8,
-- index 64 = h1), or a map keyed by square name ({ a8 = ..., h1 = ... }).
-- Cell values: 0 / false / nil / "" / "." = empty. Otherwise a piece code:
--   "Nc3", "pe5", "Q", "k"  -> first letter is the piece (N = knight),
--                             uppercase = White, lowercase = Black;
--                             anything after the letter is ignored
--   "wNc3", "bPe4"          -> explicit color prefix + uppercase piece letter
--   "white knight", "black pawn", Instances (uses .Name; gains color from
--                             Color/Team/Owner/IsWhite attributes when present)
--   numbers 1..6 / -1..-6   -> P,N,B,R,Q,K (negative = Black); 0 = empty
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
    if tv == "userdata" then -- Roblox Instance representing the piece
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

-- Accepts a FEN string, or a board table (see boardToFen above).
-- Board form: Infer(squares, opts?, historyBoards?) where opts may hold
-- stm/stmWhite/sideToMove, castling, ep, half, fullmove. History entries
-- may themselves be FEN strings or board tables.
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
    local input, active = encode(fen, historyFens)

    local h = conv3x3(input, 112, Conv.input, 64, true, active)
    for blk = 0, 5 do
        h = residualBlock(h, blk)
        if taskLib and taskLib.wait then pcall(taskLib.wait) end
    end
    local ph = conv3x3(h, 64, Conv.policy1, 64, true)
    local pol = conv3x3(ph, 64, Conv.policy, 80, false)

    local vh = conv1x1(h, 64, Conv.value, 32, true) -- flat layout = c*64+sq
    local hv = zeros(128)
    for v = 0, 127 do
        local acc, wb = WF[FC1B + v], FC1W + v * 2048
        for i = 0, 2047 do acc = acc + WF[wb + i] * vh[i + 1] end
        hv[v + 1] = acc > 0 and acc or 0
    end
    local logits = zeros(3)
    for m = 0, 2 do
        local acc, wb = WF[FC2B + m], FC2W + m * 128
        for j = 0, 127 do acc = acc + WF[wb + j] * hv[j + 1] end
        logits[m + 1] = acc
    end
    local mx = math.max(logits[1], logits[2], logits[3])
    local exps = { math.exp(logits[1] - mx), math.exp(logits[2] - mx), math.exp(logits[3] - mx) }
    local sumE = exps[1] + exps[2] + exps[3]
    local wdl = { win = exps[1] / sumE, draw = exps[2] / sumE, loss = exps[3] / sumE }

    local moves, kingSq = legalMoves(parsed)
    local scored = {}
    for _, mv in ipairs(moves) do
        scored[#scored + 1] = { move = moveUci(mv), score = moveScore(pol, mv, parsed.stmWhite) }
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

if CONFIG.RunOnLoad then
    local r = Maia.Infer(CONFIG.Fen, CONFIG.HistoryFens)
    if r.bestMove then
        print("[MaiaInfer] FEN: " .. CONFIG.Fen)
        print(string.format("[MaiaInfer] best move: %s (score %.2f)", r.bestMove, r.topMoves[1].score))
        print(string.format("[MaiaInfer] WDL win/draw/loss: %.1f%% / %.1f%% / %.1f%%",
            r.wdl.win * 100, r.wdl.draw * 100, r.wdl.loss * 100))
        local parts = {}
        for _, t in ipairs(r.topMoves) do
            parts[#parts + 1] = string.format("%s (%.2f)", t.move, t.score)
        end
        print("[MaiaInfer] top moves: " .. table.concat(parts, ", "))
    else
        print("[MaiaInfer] no legal moves (" .. tostring(r.status) .. ") for FEN: " .. CONFIG.Fen)
    end
end

return Maia
