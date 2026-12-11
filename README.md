# HIP - Hardware Image Processor Project - ECE 544

This project implements a custom image processor, called the Hardware Image Processor (HIP), for attachment to a Microblaze Classic system on the Nexys A7. The HIP supports the following image algorithms:
<table>
  <tr>
    <td align="center">
      <ul align="left">
        <li>Passthrough</li>
        <li>Sobel Edge Detection</li>
        <li>Custom Convolution</li>
        <ul align="left">
          <li>Box Blur</li>
          <li>Gaussian Blur</li>
          <li>Sharpen</li>
          <li>Edge</li>
          <li>Laplacian</li>
        </ul>
        <li>Point Operations</li>
        <ul align="left">
          <li>Greyscale</li>
          <li>Binary Threshold</li>
        </ul>
      </ul>
    </td>
    <td align="center">
      <img width="1095" height="842" alt="image" src="https://github.com/user-attachments/assets/d778a67f-2440-4a20-95a4-e8e4f1e19307" style="width: 70%; height: auto;"/>
    </td>
  </tr>
</table>

## Block Diagram
This diagram shows our system at a high level. A Python program is used to configure the HIP system with the algorithm and settings to apply to images via UART commands to the FPGA. Configuration is set to the HIP via AXI-4 Lite transactions, which propagate to the transform controller's pipeline elements. Once the configuration is complete, the Python program will send image data over UART to the FPGA, where the Microblaze will forward it to the DMA controller using its AXI-4 Stream controller port. The Microblaze configures a DMA transfer to write the AXI-4 Stream traffic to the DDR. Once the full image is stored in the DDR, the transform controller begins reading image data from the DDR using its AXI-4 Full controller module. The incoming read pixel data is pushed through the image processing pipeline. The processed output image pixels are then stored back into the DDR. When the transform completes, the Microblaze is notified via an interrupt. The Microblaze will initiate a new DMA transfer to read data from DDR into its AXI-4 Stream peripheral port, where it can then send it back to the Python program via UART.

<p align="center">
<img width="1166" height="543" alt="image" src="https://github.com/user-attachments/assets/dbef87cb-b799-403f-bf32-f6d7357c5ea8" style="width: 60%; height: auto;"/>
</p>

## HIP Hierarchy Block
The system revolves around our custom RTL packaged as an AXI IP called the HIP Transform Controller. The IP contains 3 components: an AXI-4 Lite peripheral module (to connect to Microblaze’s peripheral AXI Interconnect), an AXI-4 Full controller module (for reading and writing to the DDR through the AXI SmartInterconnect), and the transform controller, which instantiates the whole pipeline with control logic.

<p align="center">
<img width="723" height="301" alt="HIPTransformController drawio" src="https://github.com/user-attachments/assets/e626f850-3987-46c0-9594-42387b49ac2f" style="width: 60%; height: auto;"/>
</p>

## Pipeline Diagram
Image data is passed through this pipeline. The input/output FIFOs are used to compensate for any disturbances in read/write traffic between the transform controller and DDR. The pre-point operation module applies greyscaling and thresholding to the pixel data. The execution unit contains all of the convolution-related blocks. A 2D sliding window module is used to format the incoming pixel data stream into nxn windows. This allows the convolution units to perform convolution between the nxn windows and their provided kernel. Each convolution unit is replicated 3 times to handle all 3 RGB channels per pixel. These convolution unit bundles are multiplied according to the convolution latency to eliminate gaps in the pixel processing stream. In this unit, there are 2 pipelines: a Sobel pipeline and a custom convolution pipeline. The convolution pipeline performs a single convolution on each incoming window and sends its output pixel to the next stage in the pipeline. As for the Sobel pipeline, Sobel requires two convolutions to compute both the Gx and Gy vectors. The magnitude of both vectors is computed using an alpha-max, beta-min square-root approximation, since square-root computation is expensive on hardware. The pipeline selection is configured by the user. The output pixel stream goes through a post-point operation module that applies greyscaling and thresholding to the pixel data. The data then settles into the output FIFO where it will be sent back to DDR.

<p align="center">
<img width="2083" height="975" alt="TransformController drawio" src="https://github.com/user-attachments/assets/6ba0ded2-304a-49ef-8ea8-f7a43049b4b9" style="width: 70%; height: auto;"/>
</p>

## Results

These are several examples of processed images from the HIP system. 

<table>
  <tr>
    <td align="center">
      <img width="640" height="427" alt="rose" src="https://github.com/user-attachments/assets/77cfff1f-8b1a-4740-a352-0b9cd7e29f67" style="width: 100%; height: auto;"/><br>
      <sub><b>Original</b></sub>
    </td>
    <td align="center">
      <img width="640" height="427" alt="rose_sobel" src="https://github.com/user-attachments/assets/d5d4c5f7-5802-4b2b-bcc2-0766c24a141b" style="width: 100%; height: auto;"/><br>
      <sub><b>Sobel</b></sub>
    </td>
    <td align="center">
      <img width="640" height="427" alt="rose_box" src="https://github.com/user-attachments/assets/e53ac454-6412-4db2-84d4-39635aaa2eec" style="width: 100%; height: auto;"/><br>
      <sub><b>Box Blur</b></sub>
    </td>
    <td align="center">
      <img width="640" height="427" alt="rose_gaussian" src="https://github.com/user-attachments/assets/7c10e0de-58a9-4398-8f04-05bcdf1f8d3d" style="width: 100%; height: auto;"/><br>
      <sub><b>Gaussian</b></sub>
    </td>
  </tr>
</table>

<table>
  <tr>
    <td align="center">
      <img width="640" height="427" alt="rose_sharpen" src="https://github.com/user-attachments/assets/29aff4ef-df92-4130-8321-3666c8f13f47" style="width: 100%; height: auto;"/><br>
      <sub><b>Sharpen</b></sub>
    </td>
    <td align="center">
      <img width="640" height="427" alt="rose_edge" src="https://github.com/user-attachments/assets/4fe65e7a-b6ba-468f-9fa8-2ad949a1f9e4" style="width: 100%; height: auto;"/><br>
      <sub><b>Edge</b></sub>
    </td>
    <td align="center">
      <img width="640" height="427" alt="rose_laplacian" src="https://github.com/user-attachments/assets/3672fac9-63b4-4029-ba53-200133c25738" style="width: 100%; height: auto;"/><br>
      <sub><b>Laplacian</b></sub>
    </td>
    <td align="center">
      <img width="640" height="427" alt="rose_emboss" src="https://github.com/user-attachments/assets/1a60a481-dccc-45cb-a48c-a1d0645b63f0" style="width: 100%; height: auto;"/><br>
      <sub><b>Emboss</b></sub>
    </td>
  </tr>
</table>


<table>
  <tr>
    <td align="center">
      <img width="640" height="427" alt="rose_passthrough_threshold_128" src="https://github.com/user-attachments/assets/e91fe25b-de42-4a48-9da4-01b2afd2e792" style="width: 100%; height: auto;"/><br>
      <sub><b>Passthrough + Threshold 128</b></sub>
    </td>
    <td align="center">
      <img width="640" height="427" alt="rose_passthrough_greyscale_bt601" src="https://github.com/user-attachments/assets/d8c6c0e4-088a-4c35-93e5-e2d801ef6b60" style="width: 100%; height: auto;"/><br>
      <sub><b>Passthrough + Greyscale BT.601</b></sub>
    </td>
    <td align="center">
      <img width="640" height="427" alt="rose_pre-gs_sobel_post-thr" src="https://github.com/user-attachments/assets/ccaff3b0-b652-4a57-aa5e-f65781230cd4" style="width: 100%; height: auto;"/><br>
      <sub><b>Pre-Greyscale BT.601 + Sobel + Post-Threshold 128</b></sub>
  </tr>
</table>



