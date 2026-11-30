#!/bin/sh
# Reset only mac-eq’s Accessibility decision for the current user.
exec /usr/bin/tccutil reset Accessibility local.audio.mac-eq
