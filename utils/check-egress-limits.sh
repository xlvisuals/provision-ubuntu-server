#!/bin/bash

[ "$(id -u)" -eq 0 ] || { echo "Run as root (sudo)."; exit 1; }

echo ""
echo "Checking logged egress limits"
echo "journalctl -k --since \"-3 day\" | grep 'egress-limits:'"
echo ""

journalctl -k --since "-3 day" | grep 'egress-limits:'

echo ""
echo "Done"
echo
echo "When nothing unexpected shows up any more, switch to enforce mode:"
echo "sudo sed -i 's/^mode log/mode enforce/' /etc/egress-limits.conf && sudo /usr/local/sbin/egress-limits apply"
echo ""

