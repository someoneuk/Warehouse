# MaiaInfer.luau API

```lua
local Maia = loadstring(game:HttpGet("https://raw.githubusercontent.com/someoneuk/Warehouse/refs/heads/main/Libraries/chess-engine/MaiaInfer.luau"))()
```

## `Maia.Infer(fen, historyFens?)`

```lua
local r = Maia.Infer("rnbqkbnr/pppppppp/8/8/4P3/8/PPPP1PPP/RNBQKBNR b KQkq - 0 1")
-- Output: r.bestMove == "e7e5" -- pawn from e7 to e5 (from-square + to-square)
-- Output: r.wdl.win ~= 0.431
-- Output: r.topMoves[1].move == "e7e5"
-- Output: r.status == "ok"
```

- `fen` — position to evaluate.
- `historyFens` — optional previous positions, most recent first.

Board form: `Maia.Infer(squares, opts?, historyBoards?)` — see
`Maia.InferBoard` below. When calling this form directly, `opts` must
contain at least one of `stmWhite`, `stm`, `sideToMove`, or `castling`,
otherwise it is treated as history.

## `Maia.InferBoard(squares, opts?, historyBoards?)`

```lua
local r = Maia.InferBoard(mySquares, { stm = "b" }) -- mySquares = board after 1.e4
-- Output: r.bestMove == "e7e5"
-- Output: r.wdl.win ~= 0.431
```

Same as the board form of `Maia.Infer`: converts the board, runs the
model, and returns the same result table.

## `Maia.BestMove(...)`

```lua
local move = Maia.BestMove(fen)                      -- fen = position after 1.e4
-- Output: "e7e5"

local move2 = Maia.BestMove(mySquares, { stm = "b" }) -- board form, same position
-- Output: "e7e5"
```

Same arguments as `Maia.Infer`. Returns only `bestMove`, for when you
just need the move.

## `Maia.BoardToFen(squares, opts?)`

```lua
local fen = Maia.BoardToFen(mySquares, { stm = "b" }) -- mySquares = board after 1.e4
-- Output: "rnbqkbnr/pppppppp/8/8/4P3/8/PPPP1PPP/RNBQKBNR b KQkq - 0 1"
```

Returns the FEN string for a board table, without running inference.

## Board input (`squares`)

Either an array of 64 cells in order `a8, b8, ..., h8, a7, ..., h1`, or a
map keyed by square name: `{ a8 = "r", e4 = "Pe4", h1 = "R" }`.

Cell values:

- `0`, `false`, `nil`, `""` — empty square.
- `"Nc3"`, `"pe5"`, `"Q"`, `"k"` — first letter is the piece (`N` =
  knight); uppercase = White, lowercase = Black; text after the letter
  is ignored.
- `"wNc3"`, `"bPe4"` — colour prefix + uppercase piece letter.
- `"white knight"`, `"black pawn"` — piece word with a colour word.
- Numbers `1..6` = `P,N,B,R,Q,K`, negative = Black, `0` = empty.
- Tables with a `Name`/`name`/`Piece`/`piece`/`Type`/`type` string field,
  and Roblox `Instance`s (by `Name`, colour overridable via `Color`/
  `Team`/`Owner`/`IsWhite` attributes) — parsed as above.

```lua
local squares = { a8 = "ra8", b8 = "nb8", c8 = "bb8", e4 = "Pe4" } -- sparse map form
local fen = Maia.BoardToFen(squares, { stm = "b" })
-- Output: "rnb5/8/8/8/4P3/8/8/8 b - - 0 1" -- only the squares you set; rest empty
```

## Options (`opts`)

| Field | Values | Default |
|---|---|---|
| `stmWhite` | boolean | `true` |
| `stm` / `sideToMove` | `"w"`/`"white"`/`true` = White, otherwise Black | used only if `stmWhite` is absent |
| `castling` | e.g. `"KQkq"`, `"-"` | inferred from king/rook home squares |
| `ep` / `enPassant` | e.g. `"e3"`, `"-"`, or square number `0..63` (`a1 = 0`) | `"-"` |
| `half` / `halfmove` | number | `0` |
| `fullmove` / `full` | number | `1` |

## Return value

`Maia.Infer` / `Maia.InferBoard` return a table:

| Field | Meaning |
|---|---|
| `bestMove` | UCI move as from-square + to-square (`"e2e4"` = pawn e2→e4, `"a7a8q"` = promotion to queen) with the highest model score among legal moves; `nil` if there are none |
| `wdl` | `{ win, draw, loss }` probabilities for the side to move, from the model's value head |
| `topMoves` | up to 5 `{ move, score }` entries, best first; `score` is the raw policy logit, only comparable within the same position |
| `legalMoveCount` | number of legal moves found |
| `status` | `"ok"`, `"checkmate"`, or `"stalemate"` |
| `fen` | the FEN evaluated (generated from the board, for board input) |

Example (start position):

```lua
local r = Maia.Infer("rnbqkbnr/pppppppp/8/8/8/8/PPPPPPPP/RNBQKBNR w KQkq - 0 1")
-- Output: r.bestMove == "e2e4"
-- Output: r.wdl.win ~= 0.485, r.wdl.draw ~= 0.067, r.wdl.loss ~= 0.448
-- Output: r.topMoves[1] == { move = "e2e4", score = 14.31 }
-- Output: r.legalMoveCount == 20
-- Output: r.status == "ok"
```
