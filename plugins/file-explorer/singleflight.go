package main

import "sync"

type sfCall[V any] struct {
	wg  sync.WaitGroup
	val V
	err error
}

// sfGroup is a lightweight, zero-dependency singleflight group that deduplicates
// concurrent in-flight calls for the same key.
type sfGroup[K comparable, V any] struct {
	mu sync.Mutex
	m  map[K]*sfCall[V]
}

// Do executes and returns the result of fn, ensuring that only one execution is
// in-flight for a given key at a time. Concurrent callers with the same key wait
// for the original call to complete and receive the same result and error.
func (g *sfGroup[K, V]) Do(key K, fn func() (V, error)) (V, error) {
	g.mu.Lock()
	if g.m == nil {
		g.m = make(map[K]*sfCall[V])
	}
	if c, ok := g.m[key]; ok {
		g.mu.Unlock()
		c.wg.Wait()
		return c.val, c.err
	}
	c := new(sfCall[V])
	c.wg.Add(1)
	g.m[key] = c
	g.mu.Unlock()

	defer func() {
		g.mu.Lock()
		delete(g.m, key)
		g.mu.Unlock()
		c.wg.Done()
	}()

	c.val, c.err = fn()
	return c.val, c.err
}
