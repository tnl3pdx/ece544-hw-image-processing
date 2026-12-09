# Software Directory
This folder contains the software such as the application and driver code used in this project.
- app: Application Code
- driver: Driver Directory
  - hip: Hardware Image Processor Driver
  - mbc_wb: Microblaze Classic + Wishbone Drivers
- tools: Testing scripts for testing the HIP system
- client: The CLI and GUI programs to interface with the board

The client CLI (`python3 sw/client/transform.py --help`) prints periodic
sending and receiving progress. The GUI (`python3 sw/client/transform_gui.py`)
shows separate bars for both directions. Sending progress counts pixels whose
DATA frames were acknowledged; receiving progress counts pixels in valid
FRAME_READ replies. A transfer error leaves the bars at their last valid values.
