#include "StitchCut.h"

#include <stdlib.h>
#include <string.h>

// The cheapest split of a grid in two, as the largest flow that fits through it (Boykov and Kolmogorov's way of
// finding one: two trees of cells that still have room, one grown from each end; where they touch there's a path
// with room, which is filled; the cells that cuts off look for another way in, or drop out of their tree).
//
// Each cell has room toward its four neighbors and toward one of the two ends: what it would cost to be on the
// other side from that neighbor, or from that end.

enum { RIGHT = 0, LEFT = 1, DOWN = 2, UP = 3, END = 4, ORPHAN = 5, NONE = 6 };
enum { FREE = 0, STAYS = 1, GOES = 2 };

typedef struct {
    int w, h;
    const uint8_t *in;
    /// What room is left from each cell toward each neighbor.
    float *room[4];
    /// What room is left between a cell and its end: above 0 from the staying end, below 0 toward the going end.
    float *end;
    uint8_t *tree;
    uint8_t *parent;
    int *stamp, *depth;
    /// The cells whose trees may still grow, in a line (-2: not in it, -1: its last).
    int *next, first, last;
    int *orphans, orphanFirst, orphanCount, orphanRoom;
    int now;
} cut;

static inline int neighbor(const cut *c, int i, int d) {
    int x = i % c->w, j;
    switch (d) {
    case RIGHT: if (x + 1 >= c->w) return -1; j = i + 1; break;
    case LEFT: if (x == 0) return -1; j = i - 1; break;
    case DOWN: j = i + c->w; if (j >= c->w * c->h) return -1; break;
    default: j = i - c->w; if (j < 0) return -1; break;
    }
    return c->in[j] ? j : -1;
}

static inline void activate(cut *c, int i) {
    if (c->next[i] != -2) return;
    c->next[i] = -1;
    if (c->last >= 0) c->next[c->last] = i; else c->first = i;
    c->last = i;
}

static int next_active(cut *c) {
    while (c->first >= 0) {
        int i = c->first;
        c->first = c->next[i];
        if (c->first < 0) c->last = -1;
        c->next[i] = -2;
        if (c->tree[i] != FREE) return i;
    }
    return -1;
}

static int orphan(cut *c, int i) {
    if (c->orphanFirst + c->orphanCount == c->orphanRoom) {
        if (c->orphanFirst > 0) {
            memmove(c->orphans, c->orphans + c->orphanFirst, sizeof(int) * (size_t)c->orphanCount);
            c->orphanFirst = 0;
        } else {
            int room = c->orphanRoom * 2;
            int *more = realloc(c->orphans, sizeof(int) * (size_t)room);
            if (!more) return 0;
            c->orphans = more; c->orphanRoom = room;
        }
    }
    c->parent[i] = ORPHAN;
    c->orphans[c->orphanFirst + c->orphanCount++] = i;
    return 1;
}

/// Fills the path through the edge from `a` (of the staying tree) toward `b` (of the going tree, `d` from a).
static int fill_path(cut *c, int a, int d, int b) {
    float least = c->room[d][a];
    int v;
    for (v = a; c->parent[v] != END; ) {
        int pd = c->parent[v], p = neighbor(c, v, pd);
        if (c->room[pd ^ 1][p] < least) least = c->room[pd ^ 1][p];
        v = p;
    }
    if (c->end[v] < least) least = c->end[v];
    for (v = b; c->parent[v] != END; ) {
        int pd = c->parent[v], p = neighbor(c, v, pd);
        if (c->room[pd][v] < least) least = c->room[pd][v];
        v = p;
    }
    if (-c->end[v] < least) least = -c->end[v];

    c->room[d][a] -= least; c->room[d ^ 1][b] += least;
    for (v = a; c->parent[v] != END; ) {
        int pd = c->parent[v], p = neighbor(c, v, pd);
        c->room[pd ^ 1][p] -= least; c->room[pd][v] += least;
        if (c->room[pd ^ 1][p] <= 0 && !orphan(c, v)) return 0;
        v = p;
    }
    c->end[v] -= least;
    if (c->end[v] <= 0 && !orphan(c, v)) return 0;
    for (v = b; c->parent[v] != END; ) {
        int pd = c->parent[v], p = neighbor(c, v, pd);
        c->room[pd][v] -= least; c->room[pd ^ 1][p] += least;
        if (c->room[pd][v] <= 0 && !orphan(c, v)) return 0;
        v = p;
    }
    c->end[v] += least;
    if (c->end[v] >= 0 && !orphan(c, v)) return 0;
    return 1;
}

/// A cell cut off from its tree looks for a neighbor of that tree with room and a way back to the end; without
/// one it drops out, and the cells that hung on it are cut off in turn.
static int adopt(cut *c, int v) {
    int mine = c->tree[v], best = -1, bestDepth = 1 << 30;
    for (int d = 0; d < 4; d++) {
        int j = neighbor(c, v, d);
        if (j < 0 || c->tree[j] != mine) continue;
        float room = mine == STAYS ? c->room[d ^ 1][j] : c->room[d][v];
        if (room <= 0) continue;
        // Does it still hang on its end?
        int far = 0, u = j, found = 1;
        for (;;) {
            if (c->stamp[u] == c->now) { far += c->depth[u]; break; }
            int pd = c->parent[u];
            far++;
            if (pd == END) { c->stamp[u] = c->now; c->depth[u] = 1; break; }
            if (pd == ORPHAN || pd == NONE) { found = 0; break; }
            u = neighbor(c, u, pd);
        }
        if (!found) continue;
        if (far < bestDepth) { best = d; bestDepth = far; }
        for (u = j; c->stamp[u] != c->now; u = neighbor(c, u, c->parent[u])) { c->stamp[u] = c->now; c->depth[u] = far--; }
    }
    if (best >= 0) {
        c->parent[v] = (uint8_t)best;
        c->stamp[v] = c->now;
        c->depth[v] = bestDepth + 1;
        return 1;
    }
    for (int d = 0; d < 4; d++) {
        int j = neighbor(c, v, d);
        if (j < 0 || c->tree[j] != mine) continue;
        float room = mine == STAYS ? c->room[d ^ 1][j] : c->room[d][v];
        if (room > 0) activate(c, j);
        if (c->parent[j] == (d ^ 1) && !orphan(c, j)) return 0;
    }
    c->tree[v] = FREE;
    c->parent[v] = NONE;
    return 1;
}

int iv_grid_cut(int w, int h, const uint8_t *in, const float *costZero, const float *costOne, const float *right, const float *down,
                uint8_t *labels) {
    if (w <= 0 || h <= 0 || !in || !costZero || !costOne || !right || !down || !labels) return 0;
    size_t n = (size_t)w * h;
    cut c = { .w = w, .h = h, .in = in, .first = -1, .last = -1, .orphanRoom = 1024 };
    int ok = 0;
    for (int d = 0; d < 4; d++) c.room[d] = calloc(n, sizeof(float));
    c.end = calloc(n, sizeof(float));
    c.tree = calloc(n, 1);
    c.parent = malloc(n);
    c.stamp = calloc(n, sizeof(int));
    c.depth = calloc(n, sizeof(int));
    c.next = malloc(sizeof(int) * n);
    c.orphans = malloc(sizeof(int) * (size_t)c.orphanRoom);
    if (!c.room[0] || !c.room[1] || !c.room[2] || !c.room[3] || !c.end || !c.tree || !c.parent || !c.stamp || !c.depth || !c.next || !c.orphans) goto done;

    for (size_t i = 0; i < n; i++) {
        c.next[i] = -2;
        c.parent[i] = NONE;
        if (!in[i]) continue;
        int x = (int)(i % (size_t)w);
        if (x + 1 < w && in[i + 1] && right[i] > 0) c.room[RIGHT][i] = c.room[LEFT][i + 1] = right[i];
        if (i + (size_t)w < n && in[i + w] && down[i] > 0) c.room[DOWN][i] = c.room[UP][i + w] = down[i];
        c.end[i] = costOne[i] - costZero[i];
    }
    for (size_t i = 0; i < n; i++) {
        if (!in[i] || c.end[i] == 0) continue;
        c.tree[i] = c.end[i] > 0 ? STAYS : GOES;
        c.parent[i] = END;
        c.depth[i] = 1;
        activate(&c, (int)i);
    }

    int current = -1;
    for (;;) {
        int i = current;
        current = -1;
        if (i >= 0 && c.tree[i] == FREE) i = -1;
        if (i < 0 && (i = next_active(&c)) < 0) break;
        // Its tree grows into the free cells around it that it has room toward, until it touches the other tree.
        int mine = c.tree[i], a = -1, b = -1, through = 0;
        for (int d = 0; d < 4; d++) {
            int j = neighbor(&c, i, d);
            if (j < 0) continue;
            float room = mine == STAYS ? c.room[d][i] : c.room[d ^ 1][j];
            if (room <= 0) continue;
            if (c.tree[j] == FREE) {
                c.tree[j] = (uint8_t)mine;
                c.parent[j] = (uint8_t)(d ^ 1);
                c.stamp[j] = c.stamp[i];
                c.depth[j] = c.depth[i] + 1;
                activate(&c, j);
            } else if (c.tree[j] != mine) {
                if (mine == STAYS) { a = i; b = j; through = d; } else { a = j; b = i; through = d ^ 1; }
                break;
            } else if (c.stamp[j] <= c.stamp[i] && c.depth[j] > c.depth[i]) {
                // (A shorter way to its end.)
                c.parent[j] = (uint8_t)(d ^ 1);
                c.stamp[j] = c.stamp[i];
                c.depth[j] = c.depth[i] + 1;
            }
        }
        c.now++;
        if (a < 0) continue;
        current = i;
        if (!fill_path(&c, a, through, b)) goto done;
        while (c.orphanCount > 0) {
            int v = c.orphans[c.orphanFirst++];
            c.orphanCount--;
            if (c.orphanCount == 0) c.orphanFirst = 0;
            if (!adopt(&c, v)) goto done;
        }
    }
    for (size_t i = 0; i < n; i++) if (in[i]) labels[i] = c.tree[i] == GOES;
    ok = 1;

done:
    for (int d = 0; d < 4; d++) free(c.room[d]);
    free(c.end); free(c.tree); free(c.parent); free(c.stamp); free(c.depth); free(c.next); free(c.orphans);
    return ok;
}
