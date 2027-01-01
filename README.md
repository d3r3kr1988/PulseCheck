# Pulse Check

Shows how many more mobs you need to kill, and about how long it will take, to reach your next level in **WoW Forever**. It also tracks your XP and gold per hour. It used to be called Mobs to Level.

![The Pulse Check window, showing 26 mobs and about 17 minutes to the next level, plus XP and gold figures](screenshots/pulse-check.png)

## Download and install

1. Go to the [latest release](https://github.com/d3r3kr1988/PulseCheck/releases/latest) and download the `PulseCheck` zip file listed under **Assets**.
2. Unzip it, then copy **both folders**, `PulseCheck` and `MobsToLevel`, into your AddOns folder: `World of Warcraft\_forever_\Interface\AddOns`
3. If you had Mobs to Level, let the new `MobsToLevel` folder replace your old one.
4. Check that you end up with `AddOns\PulseCheck\PulseCheck.toc`.
5. Restart the game.

**Why two folders?** The small `MobsToLevel` folder carries over your settings and statistics from the old addon, the first time each character logs in. Once you've logged in on all of them, you can delete it. If you never used Mobs to Level, you don't need it.

## How to use it

Kill a few mobs, and the window fills in. The estimates are based on your recent kills, so they change as you play.

- Hover over the window for a breakdown of your XP and gold.
- Click the **gear** to open the options.
- Click the **- / +** button to shrink the window or bring it back.
- Type `/mtl` to hide or show the window.

## Options

- Choose which lines to show. Some, such as rested XP and loot value per hour, start turned off.
- Set how many minutes of play the estimates use. It starts at 10. You can also base the averages on your last few kills.
- Choose whether quest XP counts toward your XP per hour.
- Change the window's size and how see-through it is.

Loot value is what a vendor would pay for the items you loot.

## Party features (in development)

In a party, people who have Pulse Check can see each other's progress on a **Party** tab. This part is still being worked on.

It starts turned on and shares your XP, kills and session figures with your party. Gold is only shared if you turn it on. Type `/mtl party share` to see or change what you share, or `/mtl party off` to turn it all off.

## Commands

`/pulse` and `/pulsecheck` work the same as `/mtl`.

| Command | What it does |
| --- | --- |
| `/mtl` | Show or hide the window |
| `/mtl options` | Open the options |
| `/mtl 10` | Set how many minutes of play the estimates use |
| `/mtl reset` | Reset your XP and kill statistics |
| `/mtl resetgold` | Start the gold count over |
| `/mtl pause` or `/mtl resume` | Pause or resume tracking |
| `/mtl lock` | Lock the window in place, or unlock it |
| `/mtl party` | Show the party status |
| `/mtl help` | List the commands in chat |

## Requests and problems

Ask for a feature or report a problem [here](https://github.com/d3r3kr1988/PulseCheck/issues/new/choose).
