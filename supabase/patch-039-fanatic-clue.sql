-- Patch 039: "This boss lurks west of the Lava Maze" also fits the King Black Dragon (Dec 6 2026). The KBD's lair is
-- reached from the Lava Maze Dungeon's western entrance, which the wiki puts west of the Lava Maze in level 42
-- Wilderness, the same spot as the Chaos Fanatic. The Fanatic stands on the surface; the KBD is underground.
-- (First wording named his "chaotic clouds": far too easy, Jeff. This one only rules the dragon out.)
update public.clues
   set clue = 'This boss lurks out in the open, west of the Lava Maze.'
 where id = 'what-boss-am-i:de76394e80';
