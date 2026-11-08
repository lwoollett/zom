# zom-jukebox

A music library that exercises the collection surfaces the auction-house
doesn't touch: persistent **sets**, **multi-dictionaries**, **ordered
sequences** with in-place edits, **owned collection-valued properties**
(their lifetime is bound to the owner), **compound member keys**, and
**class-extent scans** (`allInstances`), plus the `TimeStamp` blessed
scalar.

```sh
zig build run-jukebox -- --seed    # load the starter library
```

## The model

```text
Library (singleton, root "library")
  ├── crate  : SetRef(Track)            owned set
  └── genres : DictRef(Track, text)     owned multi-dictionary
Artist
  └── Track  [member key = (album, track_no), unique]
Playlist
  └── tracks : SeqRef(Track)            owned sequence
```

Deleting a playlist deletes **its sequence** (entries, never members) —
`pl del` prints the count and `stats` shows the collections row go away.
Deleting the Library would take the crate and genre index with it by the
same rule.

## Console reference

**library**: `seed` · `artists` · `catalog <artist>` (member-key order —
albums group by length-framed string order, track numbers ascend inside)
· `search <text>` (`allInstances` scan) · `genres` / `genre <name>`
(multi-dict)

**crate** (set): `crate` · `crate add <serial>` · `crate rm <serial>`

**playlists** (sequence): `pl` · `pl new <name>` · `pl add <name>
<serial>` (append) · `pl insert <name> <pos> <serial>` (shifts the tail)
· `pl rm <name> <pos>` · `pl swap <name> <a> <b>` — one `seqSwap`, the
O(1) in-place exchange, no tail rewrite · `pl play <name>` · `pl del
<name>` (owned-seq cascade)

**housekeeping**: `stats` (`inspect`) · `certify` (logical certifier) ·
`quit`

Default database: `~/.jukebox.db` (`--db PATH` to override). The event
log lands next to it.

## Testing

`zig build test` includes the jukebox suite (`jukebox_test.zig`):
bootstrap idempotence, compound-key uniqueness as a `duplicate_key`
conflict, member-key ordering, multi-dict grouping, playlist ordering
across append/swap/insert/remove, owned-seq deletion (collections row
count drops, members survive), crate persistence across restart, and a
certifier pass over the whole graph.
