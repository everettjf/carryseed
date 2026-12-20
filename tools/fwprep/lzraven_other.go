// SPDX-License-Identifier: GPL-3.0-or-later

//go:build !darwin && !linux

package main

func init() {
	otaDecoder = func() (blockDecoder, func(), error) { return nil, nil, errNoDecoder }
}
