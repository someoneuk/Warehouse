--!native
--!optimize 2
local readf32, writef32, readi16 = buffer.readf32, buffer.writef32, buffer.readi16

local function zeros(n)
    local t = {}
    for i = 1, n do t[i] = 0 end
    return t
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

-- Tiny NNUE (minifish HL64): int16 buffer [FT(own,pt,sq,64) | FTbias64 | outW128 | outB]
local NNUEBUF = buffer.fromstring(decodeBase64(((getgenv and getgenv().NNUEWeights) or loadstring(game:HttpGet("https://raw.githubusercontent.com/someoneuk/Warehouse/refs/heads/main/Libraries/chess-engine/maia.luau"))()).WeightsBase64))

local function isWhite(code) return code >= 65 and code <= 90 end
local PT_OF = { p = 0, n = 1, b = 2, r = 3, q = 4, k = 5 }

local function truncDiv(a, b)
    if a >= 0 then return math.floor(a / b) end
    return -math.floor(-a / b)
end

local accW = buffer.create(64 * 4)
local accB = buffer.create(64 * 4)

local function evaluate(p)
    local board = p.board
    local kingW, kingB = -1, -1
    for sq = 0, 63 do
        local pc = board[sq + 1]
        if pc == "K" then kingW = sq elseif pc == "k" then kingB = sq end
    end
    for i = 0, 63 do
        local b = readi16(NNUEBUF, (49152 + i) * 2)
        writef32(accW, i * 4, b)
        writef32(accB, i * 4, b)
    end
    for sq = 0, 63 do
        local pc = board[sq + 1]
        if pc then
            local white = isWhite(string.byte(pc))
            local pt = PT_OF[string.lower(pc)]
            local f0, r0 = sq % 8, math.floor(sq / 8)
            for pov = 0, 1 do
                local f, r = f0, r0
                local kingSq = (pov == 0) and kingW or kingB
                if kingSq >= 0 and (kingSq % 8) > 3 then f = 7 - f end
                if pov == 1 then r = 7 - r end
                local own = ((pov == 0) == white) and 0 or 1
                local base = (own * 24576 + pt * 4096 + (f + 8 * r) * 64) * 2
                local acc = (pov == 0) and accW or accB
                for i = 0, 63 do
                    writef32(acc, i * 4, readf32(acc, i * 4) + readi16(NNUEBUF, base + i * 2))
                end
            end
        end
    end
    local stmAcc = p.stmWhite and accW or accB
    local othAcc = p.stmWhite and accB or accW
    local sum = 0
    for i = 0, 63 do
        local a = readf32(stmAcc, i * 4)
        if a < 0 then a = 0 elseif a > 101 then a = 101 end
        sum = sum + a * a * readi16(NNUEBUF, (49216 + i) * 2)
        local b = readf32(othAcc, i * 4)
        if b < 0 then b = 0 elseif b > 101 then b = 101 end
        sum = sum + b * b * readi16(NNUEBUF, (49216 + 64 + i) * 2)
    end
    local unsq = truncDiv(sum, 101) + readi16(NNUEBUF, 49344 * 2)
    return truncDiv(unsq * 340, 16160)
end

----------------------------------------------------------------------
-- FEN parsing
----------------------------------------------------------------------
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

----------------------------------------------------------------------
-- move generation + legality
----------------------------------------------------------------------
local KNIGHT_OFF = { {1,2},{2,1},{2,-1},{1,-2},{-1,-2},{-2,-1},{-2,1},{-1,2} }
local KING_OFF = { {0,1},{1,1},{1,0},{1,-1},{0,-1},{-1,-1},{-1,0},{-1,1} }
local DIAG = { {1,1},{1,-1},{-1,1},{-1,-1} }
local STRAIGHT = { {0,1},{0,-1},{1,0},{-1,0} }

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

local function sqName(sq)
    local f, r = sq % 8, math.floor(sq / 8)
    return string.char(97 + f) .. tostring(r + 1)
end

local function moveUci(mv)
    return sqName(mv.from) .. sqName(mv.to) .. (mv.promo or "")
end

----------------------------------------------------------------------
-- alpha-beta search + quiescence + transposition table
----------------------------------------------------------------------
local MATE = 100000
local INF = 1000000
local SEARCH_TIME = 1.5
local nodes, deadline, stopped = 0, 0, false

local zSeed = 2463534242
local function rnd32()
    zSeed = (zSeed * 1664525 + 1013904223) % 4294967296
    return zSeed
end
local ZP, ZCastle, ZEp = {}, {}, {}
for c = 1, 2 do
    ZP[c] = {}
    for pt = 0, 5 do
        ZP[c][pt] = {}
        for sq = 0, 63 do ZP[c][pt][sq] = rnd32() end
    end
end
local ZSide = rnd32()
for f = 0, 7 do ZEp[f] = rnd32() end
for m = 0, 15 do ZCastle[m] = rnd32() end

local function castlingBits(s)
    local bits = 0
    if string.find(s, "K", 1, true) then bits = bits + 1 end
    if string.find(s, "Q", 1, true) then bits = bits + 2 end
    if string.find(s, "k", 1, true) then bits = bits + 4 end
    if string.find(s, "q", 1, true) then bits = bits + 8 end
    return bits
end

local function zobrist(p)
    local h = 0
    if not p.stmWhite then h = bit32.bxor(h, ZSide) end
    h = bit32.bxor(h, ZCastle[castlingBits(p.castling)])
    if p.epFile >= 0 then h = bit32.bxor(h, ZEp[p.epFile]) end
    for sq = 0, 63 do
        local pc = p.board[sq + 1]
        if pc then
            local c = isWhite(string.byte(pc)) and 1 or 2
            h = bit32.bxor(h, ZP[c][PT_OF[string.lower(pc)]][sq])
        end
    end
    return h
end

local function applyState(p, mv)
    local board = applyMove(p.board, mv, p.stmWhite)
    local piece = p.board[mv.from + 1]
    local pk = string.lower(piece)
    local rights = {
        K = string.find(p.castling, "K", 1, true) ~= nil,
        Q = string.find(p.castling, "Q", 1, true) ~= nil,
        k = string.find(p.castling, "k", 1, true) ~= nil,
        q = string.find(p.castling, "q", 1, true) ~= nil,
    }
    if pk == "k" then
        if p.stmWhite then rights.K, rights.Q = false, false
        else rights.k, rights.q = false, false end
    end
    if mv.from == 7 then rights.K = false end
    if mv.from == 0 then rights.Q = false end
    if mv.from == 63 then rights.k = false end
    if mv.from == 56 then rights.q = false end
    if mv.to == 7 then rights.K = false end
    if mv.to == 0 then rights.Q = false end
    if mv.to == 63 then rights.k = false end
    if mv.to == 56 then rights.q = false end
    local cast = ""
    if rights.K then cast = cast .. "K" end
    if rights.Q then cast = cast .. "Q" end
    if rights.k then cast = cast .. "k" end
    if rights.q then cast = cast .. "q" end
    if cast == "" then cast = "-" end
    local isPawn = (pk == "p")
    local isCapture = (p.board[mv.to + 1] ~= false)
        or (string.find(mv.flags, "e", 1, true) ~= nil)
    local epFile, epRank = -1, -1
    if isPawn then
        local fr, tr = math.floor(mv.from / 8), math.floor(mv.to / 8)
        if math.abs(tr - fr) == 2 then
            epFile = mv.from % 8
            epRank = (fr + tr) / 2
        end
    end
    return {
        board = board,
        stmWhite = not p.stmWhite,
        castling = cast,
        epFile = epFile,
        epRank = epRank,
        half = (isPawn or isCapture) and 0 or (p.half + 1),
    }
end

local VICTIM = { p = 100, n = 300, b = 300, r = 500, q = 900, k = 0 }
local killers = {}
local history = zeros(4096)
local tt, ttCount = {}, 0

local function moveKey(mv)
    local promoCode = ({ q = 5, r = 4, b = 3, n = 2 })[mv.promo] or 0
    return mv.from * 4096 + mv.to * 64 + promoCode
end

local function ttStore(key, depth, score, flag, mvKey)
    if ttCount > 250000 then
        tt = {}
        ttCount = 0
    end
    tt[key] = { d = depth, s = score, f = flag, m = mvKey }
    ttCount = ttCount + 1
end

local function orderMoves(p, moves, ttMoveKey, ply)
    local scored = {}
    for i, mv in ipairs(moves) do
        local key = moveKey(mv)
        local s = 0
        if ttMoveKey ~= nil and key == ttMoveKey then s = s + 10000000 end
        local target = p.board[mv.to + 1]
        if target then
            s = s + 1000000 + VICTIM[string.lower(target)] * 10
                - math.floor(VICTIM[string.lower(p.board[mv.from + 1])] / 10)
        end
        if string.find(mv.flags, "e", 1, true) then s = s + 1001000 end
        if mv.promo then s = s + 900000 + VICTIM[mv.promo] end
        local kl = killers[ply]
        if kl then
            if key == kl[1] then s = s + 500000
            elseif key == kl[2] then s = s + 400000 end
        end
        s = s + (history[mv.from * 64 + mv.to] or 0)
        scored[i] = { mv = mv, s = s }
    end
    table.sort(scored, function(a, b) return a.s > b.s end)
    local out = {}
    for i, e in ipairs(scored) do out[i] = e.mv end
    return out
end

local function qsearch(p, alpha, beta, ply)
    nodes = nodes + 1
    if nodes % 2048 == 0 and os.clock() > deadline then stopped = true end
    if stopped then return alpha end
    local moves, kingSq = legalMoves(p)
    local inCheckNow = kingSq ~= nil and isAttacked(p.board, kingSq, not p.stmWhite)
    if #moves == 0 then
        if inCheckNow then return -MATE + ply end
        return 0
    end
    local stand = evaluate(p)
    if ply >= 16 then return stand end
    local best = stand
    if not inCheckNow then
        if stand >= beta then return stand end
        if stand > alpha then alpha = stand end
    else
        best = -INF
    end
    local ordered = orderMoves(p, moves, nil, ply)
    for _, mv in ipairs(ordered) do
        local isCap = (p.board[mv.to + 1] ~= false)
            or (string.find(mv.flags, "e", 1, true) ~= nil)
            or (mv.promo ~= nil)
        if inCheckNow or isCap then
            local s = -qsearch(applyState(p, mv), -beta, -alpha, ply + 1)
            if stopped then return best end
            if s > best then best = s end
            if s > alpha then alpha = s end
            if alpha >= beta then return best end
        end
    end
    return best
end

local function negamax(p, depth, alpha, beta, ply)
    if ply > 0 then
        if p.half >= 100 then return 0 end
        if depth <= 0 then return qsearch(p, alpha, beta, ply) end
    end
    nodes = nodes + 1
    if nodes % 2048 == 0 and os.clock() > deadline then stopped = true end
    if stopped then return alpha end
    local alphaOrig = alpha
    local key = zobrist(p)
    local ent = tt[key]
    local ttMoveKey = nil
    if ent then
        ttMoveKey = ent.m
        if ply > 0 and ent.d >= depth then
            local s = ent.s
            if s > MATE - 1000 then s = s - ply elseif s < -MATE + 1000 then s = s + ply end
            if ent.f == 0 then return s end
            if ent.f == 1 then alpha = math.max(alpha, s)
            elseif ent.f == 2 then beta = math.min(beta, s) end
            if alpha >= beta then return s end
        end
    end
    local moves, kingSq = legalMoves(p)
    if #moves == 0 then
        if kingSq ~= nil and isAttacked(p.board, kingSq, not p.stmWhite) then
            return -MATE + ply
        end
        return 0
    end
    local ordered = orderMoves(p, moves, ttMoveKey, ply)
    local best, bestMvKey = -INF, nil
    for _, mv in ipairs(ordered) do
        local s = -negamax(applyState(p, mv), depth - 1, -beta, -alpha, ply + 1)
        if stopped then return alpha end
        if s > best then
            best = s
            bestMvKey = moveKey(mv)
        end
        if s > alpha then alpha = s end
        if alpha >= beta then
            if not p.board[mv.to + 1] and not mv.promo then
                local kl = killers[ply] or {}
                if kl[1] ~= bestMvKey then
                    kl[2] = kl[1]
                    kl[1] = bestMvKey
                end
                killers[ply] = kl
                local hi = mv.from * 64 + mv.to
                history[hi] = (history[hi] or 0) + depth * depth
            end
            ttStore(key, depth, best, 1, bestMvKey)
            return best
        end
    end
    local flag = (best <= alphaOrig) and 2 or 0
    ttStore(key, depth, best, flag, bestMvKey)
    return best
end

local function searchRoot(p, rootMoves)
    deadline = os.clock() + SEARCH_TIME
    stopped = false
    local completed = nil
    local ordered = orderMoves(p, rootMoves, nil, 0)
    for depth = 1, 64 do
        stopped = false
        local scores = {}
        for _, mv in ipairs(ordered) do
            local s = -negamax(applyState(p, mv), depth - 1, -INF, INF, 1)
            if stopped then break end
            scores[#scores + 1] = { move = mv, uci = moveUci(mv), score = s }
        end
        if stopped then break end
        table.sort(scores, function(a, b) return a.score > b.score end)
        completed = scores
        ordered = {}
        for i, e in ipairs(scores) do ordered[i] = e.move end
        if os.clock() >= deadline then break end
    end
    if not completed then
        completed = {}
        for _, mv in ipairs(rootMoves) do
            completed[#completed + 1] = { move = mv, uci = moveUci(mv), score = -evaluate(applyState(p, mv)) }
        end
        table.sort(completed, function(a, b) return a.score > b.score end)
    end
    return completed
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
    local moves, kingSq = legalMoves(parsed)

    local result = {
        fen = fen,
        wdl = { win = 0, draw = 1, loss = 0 },
        topMoves = {},
        legalMoveCount = #moves,
        bestMove = nil,
        status = nil,
    }
    if #moves == 0 then
        if kingSq ~= nil and isAttacked(parsed.board, kingSq, not parsed.stmWhite) then
            result.status = "checkmate"
            result.wdl = { win = 0, draw = 0, loss = 1 }
        else
            result.status = "stalemate"
        end
        return result
    end

    local scores = searchRoot(parsed, moves)
    local best = scores[1]
    result.bestMove = best.uci
    result.status = "ok"
    local cp = best.score
    if cp >= 1200 then
        result.wdl = { win = 1, draw = 0, loss = 0 }
    elseif cp <= -1200 then
        result.wdl = { win = 0, draw = 0, loss = 1 }
    else
        local a, b, c = cp * 0.01, 0, -cp * 0.01
        local m = math.max(a, b, c)
        local ea, eb, ec = math.exp(a - m), math.exp(b - m), math.exp(c - m)
        local s = ea + eb + ec
        result.wdl = { win = ea / s, draw = eb / s, loss = ec / s }
    end
    for i = 1, math.min(5, #scores) do
        result.topMoves[i] = { move = scores[i].uci, score = scores[i].score }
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
