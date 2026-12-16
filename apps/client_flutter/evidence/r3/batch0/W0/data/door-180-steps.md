| door | connects | width m | openDeg | angle@180 | isDoorOpen@180 | collision@180 | threshold step | zero-angle passable |
|---|---|---:|---:|---:|---|---|---:|---|
| entry | foyer ↔ outside | 1 | 0 | 0 | true | removed | 18 | **YES** |
| ldk_corridor | ldk ↔ corridor | 0.9 | 75 | 75 | true | removed | 18 | no |
| bed2 | bed2 ↔ corridor | 0.9 | -40 | -40 | true | removed | 18 | no |
| study | study ↔ corridor | 0.9 | -60 | -60 | true | removed | 18 | no |
| guestbath | guestbath ↔ corridor | 0.8 | 0 | 0 | true | removed | 18 | **YES** |
| laundry | laundry ↔ corridor | 0.8 | 0 | 0 | true | removed | 18 | **YES** |
| master | master ↔ gallery | 0.9 | -70 | -70 | true | removed | 18 | no |
| masterbath | master ↔ masterbath | 0.8 | 30 | 30 | true | removed | 18 | no |
| closet | master ↔ closet | 0.8 | 55 | 55 | true | removed | 18 | no |

| arch (control) | connects | width m | isDoorOpen after close request + 180 steps | collision |
|---|---|---:|---|---|
| case_gallery_ldk | gallery ↔ ldk | 2 | true | removed |
| case_tea_ldk | tea ↔ ldk | 3 | true | removed |
| case_foyer_gallery | foyer ↔ gallery | 2 | true | removed |
| case_tea_foyer | tea ↔ foyer | 2 | true | removed |
