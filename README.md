# Open-Rail-Management-System

ORMS is a Lua Program for OpenComputers 1.7 and newer. Its main purpose is to control your minecraft railway including signals and switches from one place with just your mouse. It looks and works like the operator's screen (JOP) of the Czech electronic interlocking AŽD ESA 11.
</br>
</br>
Tested and developed on Minecraft 1.7.10

This project uses the [LibGrapes](https://github.com/ApelSoftCorp/LibGrapes) library, making the [MineOS](https://github.com/IgorTimofeev/MineOS) GUI library available under OpenOS

# Installation
</br>
Needed Mods:

  [OpenComputers](https://www.curseforge.com/minecraft/mc-mods/opencomputers)

  [SignalCraft](https://www.curseforge.com/minecraft/mc-mods/signalcraft)

  [SignalCraft-Integrations](https://www.curseforge.com/minecraft/mc-mods/signalcraft-integrations)
  
  [TrainCraft](https://www.curseforge.com/minecraft/mc-mods/traincraft)
  
  </br>
  
</br>

THIS VERSION DOESN'T SUPPORT RAILCRAFT SIGNALS, ONLY SIGNALCRAFT ONES! IF YOU WANT TO USE RAILCRAFT SIGNALS, USE THE OLD VERSION [HERE](https://github.com/Petsox/Open-Rail-Management-System/tree/master)

When you have all the mods installed, make a computer with an <b>internet card, display, GPU, CPU, memory, HDD</b>

Then, install OpenOS using the OpenOS floppy and run the following command, which will automatically install ORMS into <i>/home/orms</i>:

	wget -f https://raw.githubusercontent.com/Petsox/Open-Rail-Management-System/automatic-route-building/installer.lua /tmp/installer.lua && /tmp/installer.lua

This installs from the <b>automatic-route-building</b> branch -- ORMS's newest version with whole routes (every switch thrown, crossings closed, signals cleared) set by two clicks, an interlocking, track circuits and the JOP screen. It isn't merged into the more tested <a href="https://github.com/Petsox/Open-Rail-Management-System/tree/new-master">new-master</a> branch yet; if you'd rather skip it for now, use that branch instead (same command, just swap the branch name).

 Alternatively, if the Github installer doesn't work (you are getting a certificate error), you may try the alternative Pastebin installer, which will also install ORMS into <i>/home/orms</i>:

 	pastebin run -f BH2L1UFN
</br>

Make a Digital Crossing Controller named "Crossings", a Universal Digital Controller named "Switches" and a Digital Controller named "Signals" (all from SignalCraft-Integrations), and connect them to the computer with a cable from the top

Track circuits (optional, but trains are not seen without them): add a Digital Detector named "Detectors" from SignalCraft-Integrations 1.7.10-1.7 or newer (it needs SignalCraft 1.7.10-1.4.5). In the Layout Generator open Export Lua, copy the station for the detector and paste it in the window of the detector (open it with the wrench), or save it as <i>/home/orms/station.json</i> and ORMS loads it into the detector itself. Without a detector ORMS works as before: no occupancy, the routes are cancelled by hand.

Then insert your ORMS layout into config.lua generated using the tool below.

ORMS Layout Generator is available [here](https://petsox.github.io/ORMS-Layout-Generator-Web-Edition/)

`Config.Sections` in config.lua (written by the generator) are the track sections, named like the circuits of the detector: `{"k1", "1. kolej", "kolej", "71,24,8;80,24,5"}` = name of the circuit, its title, kind and cells (x, y, length). A layout without them is divided into sections by ORMS itself. `Config.Name` is an optional name of the station.

Switch speeds: a switch entry in config.lua may carry the speed through its curved position in km/h as the 7th element, `{x, y, "═", "╗", "Vy1", false, 60}` (the 6th element is the "inverted" flag, `false` for a normal switch). A route over a curved switch shows the speed aspect for the lowest such speed on the signal's segment (R100/R80/R60/R40/R30: the highest one the signal can show that does not exceed it). An AŽD 70 signal with the light indicator ("Speed Sign: Indic." in its GUI, SignalCraft newer than 1.7.10-1.5.1) also shows R30, R50, R70, R120, R140 and R160 with a number under its head; without the indicator there is no speed aspect above 100 km/h. Without the 7th element the switch counts as 40 km/h. The Layout Generator writes it from the switch properties.

  </br>

# Controls

The screen speaks Czech, with the abbreviations of the real JOP.

| Action | What it does |
| --- | --- |
| left click a main signal, then a track (or a signal) | train route (VC) |
| Shift + left click a main signal, or left click a shunting signal, then a track or a signal | shunting route (PC) |
| Shift + left click on the way | variant point: the route leads over it |
| right click | cancels the last step; with nothing chosen opens the menu of the signal, switch, track or crossing, elsewhere the menu of the station |
| menu of a signal | STUJ stop, DN clear again, RC cancel the route (5 s; 1 min / 3 min with a train approaching), AB automatic operation, ZAM block, PN calling-on signal, SERV any state by hand |
| menu of a switch | S+ / S- throw, ZAV lock, STIT label, VYL closure, NS emergency throwing |
| menu of a track | CV train number, STIT, VYL, NUZ emergency release |
| menu of a crossing | UZ close, NOT emergency opening |
| red commands | have to be confirmed: read the conditions, type A S D F and press ENTER (can be switched off in Zobrazení) |

Chosen routes wait in the command queue at the top (up to 15): VZ sets them in order, PV only those chosen now, EZ edits the queue. A grey condition clears itself, a yellow one waits for a click. F9 VZ, F10 PV, F12 cancels the current one.

Colours: grey free, red occupied or fault, green train route, white shunting route, cyan locked switch, blue signal set by hand, magenta lost communication; brown background closure, dark cyan background label.

What the interlocking does: a signal clears only with the route locked, its sections free, switches in position (with flank protection) and crossings closed; the route is released section by section behind the train; signals show the speed and what to expect at the next signal, repeating distant signals (OPr, IOPr …) and route signals (Sc, Lc) included. When the detector stops answering, all signals go to stop. Line block with the neighbouring stations is not a part of ORMS.

  </br>

# ORMS Demo layout
</br>

![image](https://github.com/Petsox/Open-Rail-Management-System/assets/63014892/c02e977b-5c90-49ea-98ce-b39681ebc592)

</br>

## ORMS throughout development
</br>
First Working version - 30.8.2022

![image](https://user-images.githubusercontent.com/92917981/234371577-79d61228-f193-4e25-810f-d66f4bd9d922.png)

</br>
Version 1.0 - 25.4.2023</br>

![image](https://user-images.githubusercontent.com/92917981/234370757-6332b3ea-0772-49a6-95ee-f9b95d0bb5ae.png)

</br>
Current Version 2.0 - 15.6.2024</br>

![image](https://github.com/Petsox/Open-Rail-Management-System/assets/63014892/c02e977b-5c90-49ea-98ce-b39681ebc592)
