package main

import (
	"context"
	"os"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"time"
)

// Month view: a read-only directory (never the writable tailclip share) with
// more than monthViewThreshold direct file entries is presented as virtual
// "YYYY-MM" folders instead of one huge flat listing. Grouping uses only the
// mtime_ms already present in the /fs/list response (no file bytes are read),
// and months are computed in UTC so the grouping is stable across time zones.
//
// Layout of a folder F that qualifies:
//   - real sub-directories of F are listed unchanged;
//   - every direct file is listed only inside its month folder F/YYYY-MM/;
//   - F/YYYY-MM/name maps back to the real file F/name.
//
// Collisions: if F already has a real sub-directory named YYYY-MM, the real
// directory wins and the virtual month folder is named "YYYY-MM (files)".
// Files with mtime <= 0 are grouped under "1970-01". File names inside one
// month never collide because they come from the same real directory.

const monthViewThreshold = 200

var monthNameRe = regexp.MustCompile(`^\d{4}-\d{2}( \(files(?: \d+)?\))?$`)

type monthGroup struct {
	name    string // virtual folder name
	files   []Entry
	modTime time.Time
}

func monthKey(e Entry) string {
	var t time.Time
	if e.MtimeMs > 0 {
		t = time.UnixMilli(e.MtimeMs).UTC()
	}
	if t.IsZero() {
		t = time.UnixMilli(0).UTC()
	}
	return t.Format("2006-01")
}

// resolveMonthGroupName picks a deterministic virtual folder name that does not
// collide with any real subdirectory in the same directory.
func resolveMonthGroupName(base string, realDirs map[string]bool) string {
	if !realDirs[base] {
		return base
	}
	candidate := base + " (files)"
	if !realDirs[candidate] {
		return candidate
	}
	for n := 2; ; n++ {
		candidate = base + " (files " + strconv.Itoa(n) + ")"
		if !realDirs[candidate] {
			return candidate
		}
	}
}

// monthGroups returns the virtual month groups for entries, or nil when the
// directory does not qualify (<= threshold direct files).
func monthGroups(entries []Entry) []monthGroup {
	files := 0
	realDirs := make(map[string]bool)
	for _, e := range entries {
		if e.IsDir {
			realDirs[e.Name] = true
		} else {
			files++
		}
	}
	if files <= monthViewThreshold {
		return nil
	}
	byName := make(map[string]*monthGroup)
	for _, e := range entries {
		if e.IsDir {
			continue
		}
		name := resolveMonthGroupName(monthKey(e), realDirs)
		g := byName[name]
		if g == nil {
			g = &monthGroup{name: name}
			byName[name] = g
		}
		g.files = append(g.files, e)
		if mt := e.ModTime(); mt.After(g.modTime) {
			g.modTime = mt
		}
	}
	out := make([]monthGroup, 0, len(byName))
	for _, g := range byName {
		out = append(out, *g)
	}
	sort.Slice(out, func(i, j int) bool { return out[i].name < out[j].name })
	return out
}

// monthResolution is the result of mapping a virtual path.
type monthResolution struct {
	kind    int // 0 = not a month path, 1 = month dir, 2 = file in month
	realRel string
	group   monthGroup // for kind 1
	entry   Entry      // for kind 2
}

// resolveMonthPath checks whether relPath (inside a read-only share) goes
// through a virtual month folder and maps it to the real path.
func (v *VirtualFS) resolveMonthPath(ctx context.Context, share Share, relPath string) (monthResolution, error) {
	none := monthResolution{}
	if share.IsReadWrite() || share.ID == TailClipShareID || relPath == "" {
		return none, nil
	}
	segs := strings.Split(relPath, "/")
	for i, seg := range segs {
		if !monthNameRe.MatchString(seg) {
			continue
		}
		parent := strings.Join(segs[:i], "/")
		entries, err := v.client.List(ctx, share.ID, parent)
		if err != nil {
			if os.IsNotExist(err) {
				return none, nil
			}
			return none, err
		}
		groups := monthGroups(entries)
		if groups == nil {
			continue
		}
		var grp *monthGroup
		for gi := range groups {
			if groups[gi].name == seg {
				grp = &groups[gi]
				break
			}
		}
		if grp == nil {
			continue // a real directory (or unknown name): normal handling
		}
		switch len(segs) - i {
		case 1:
			return monthResolution{kind: 1, group: *grp}, nil
		case 2:
			for _, f := range grp.files {
				if f.Name == segs[i+1] {
					real := f.Name
					if parent != "" {
						real = parent + "/" + f.Name
					}
					return monthResolution{kind: 2, realRel: real, entry: f}, nil
				}
			}
		}
		return none, os.ErrNotExist
	}
	return none, nil
}

// listMonthView returns the virtual listing for a qualifying directory, or
// (nil, false) when the directory does not qualify or the share is writable.
func (v *VirtualFS) listMonthView(share Share, entries []Entry) ([]os.FileInfo, bool) {
	if share.IsReadWrite() || share.ID == TailClipShareID {
		return nil, false
	}
	groups := monthGroups(entries)
	if groups == nil {
		return nil, false
	}
	infos := make([]os.FileInfo, 0, len(groups)+len(entries))
	for _, e := range entries {
		if e.IsDir {
			infos = append(infos, v.entryInfo(share, e))
		}
	}
	for _, g := range groups {
		mt := g.modTime
		if mt.IsZero() {
			mt = v.bootMod
		}
		infos = append(infos, &virtualFileInfo{
			name:    g.name,
			mode:    fileModeFor(true, false),
			modTime: mt,
			isDir:   true,
		})
	}
	sort.Slice(infos, func(i, j int) bool { return infos[i].Name() < infos[j].Name() })
	return infos, true
}

func (v *VirtualFS) entryInfo(share Share, e Entry) *virtualFileInfo {
	modTime := e.ModTime()
	if modTime.IsZero() {
		modTime = v.bootMod
	}
	return &virtualFileInfo{
		name:    e.Name,
		size:    e.Size,
		mode:    fileModeFor(e.IsDir, share.IsReadWrite()),
		modTime: modTime,
		isDir:   e.IsDir,
	}
}
