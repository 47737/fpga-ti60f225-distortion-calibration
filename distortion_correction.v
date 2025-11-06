// =========================================================================
// 图像畸变矫正模块 - 桶形畸变矫正（完整实现版）
// 针对SC1336摄像头，1280x720分辨率，74.25MHz像素时钟优化
// 摄像头参数：K1=-0.3201, K2=0.1145, K3=-0.0195, fx=580.0047, fy=573.9048
// =========================================================================

module distortion_correction
#(
    parameter IMG_WIDTH     = 1280,     // 图像宽度
    parameter IMG_HEIGHT    = 720,      // 图像高度  
    parameter DATA_WIDTH    = 48,       // 像素数据位宽 (RGB各16位)
    parameter PIPELINE_DEPTH = 6,       // 增加流水线深度以适应复杂计算
    
    // 畸变校正参数 - 使用Q4.12定点数格式（4位整数，12位小数）
    parameter COEFF_WIDTH   = 16,
    
    // SC1336摄像头标定参数（转换为Q4.12定点数）
    parameter K1_DEFAULT    = 16'hF4FF, // -0.3201 ≈ -0.3201 * 4096 = -1311 = 16'hF4FF
    parameter K2_DEFAULT    = 16'h0D50, // 0.1145 ≈ 0.1145 * 4096 = 469 = 16'h0D50  
    parameter K3_DEFAULT    = 16'hFF8C, // -0.0195 ≈ -0.0195 * 4096 = -80 = 16'hFF8C
    
    // 焦距参数（转换为Q10.6定点数）
    parameter FX_DEFAULT    = 16'h2440, // 580.0047 ≈ 580.0
    parameter FY_DEFAULT    = 16'h23D8  // 573.9048 ≈ 573.9
)
(
    // 系统信号
    input  wire                     clk_i,              // 像素时钟 (74.25MHz)
    input  wire                     rst_n_i,            // 异步复位(低有效)
    
    // 配置接口
    input  wire                     cfg_enable_i,       // 校正使能
    input  wire [COEFF_WIDTH-1:0]  cfg_k1_i,           // 径向畸变系数1
    input  wire [COEFF_WIDTH-1:0]  cfg_k2_i,           // 径向畸变系数2
    input  wire [COEFF_WIDTH-1:0]  cfg_k3_i,           // 径向畸变系数3
    input  wire [COEFF_WIDTH-1:0]  cfg_fx_i,           // 焦距x
    input  wire [COEFF_WIDTH-1:0]  cfg_fy_i,           // 焦距y
    
    // 输入图像接口（来自DDR3读取）
    input  wire                     vsync_i,            // 垂直同步输入
    input  wire                     hsync_i,            // 水平同步输入
    input  wire                     de_i,               // 数据有效输入
    input  wire [DATA_WIDTH-1:0]    pixel_data_i,       // 像素数据输入
    
    // 输出图像接口（到LCD时序控制）
    output reg                      vsync_o,            // 垂直同步输出
    output reg                      hsync_o,            // 水平同步输出
    output reg                      de_o,               // 数据有效输出
    output reg  [DATA_WIDTH-1:0]    pixel_data_o,       // 像素数据输出
    
    // 坐标输出（用于调试）
    output wire [10:0]              pixel_x_o,          // 当前像素X坐标
    output wire [9:0]               pixel_y_o,          // 当前像素Y坐标
    output wire [10:0]              src_x_o,            // 源像素X坐标
    output wire [9:0]               src_y_o,            // 源像素Y坐标
    output wire                     coord_valid_o,      // 坐标有效标志
    
    // 状态指示
    output wire                     correction_active_o // 校正激活状态
);

// =========================================================================
// 内部信号定义
// =========================================================================
reg [10:0] pixel_x;        // 当前像素X坐标 (0-1279)
reg [9:0]  pixel_y;        // 当前像素Y坐标 (0-719)

// 同步信号流水线
reg [5:0] vsync_pipeline;
reg [5:0] hsync_pipeline; 
reg [5:0] de_pipeline;
reg [DATA_WIDTH-1:0]     data_pipeline [0:5];

// 坐标流水线
reg [10:0] x_pipeline [0:5];
reg [9:0]  y_pipeline [0:5];

// 畸变参数寄存器
reg signed [COEFF_WIDTH-1:0] k1_reg;
reg signed [COEFF_WIDTH-1:0] k2_reg;
reg signed [COEFF_WIDTH-1:0] k3_reg;
reg signed [COEFF_WIDTH-1:0] fx_reg;
reg signed [COEFF_WIDTH-1:0] fy_reg;

// 帧计数器（用于调试）
reg [15:0] frame_counter;

// 行缓冲器 - 存储3行像素数据用于坐标计算
reg [DATA_WIDTH-1:0] line_buffer [0:2][0:IMG_WIDTH-1];
reg [9:0] line_write_ptr;
reg [1:0] buffer_write_index;

// 校正计算中间信号
reg signed [31:0] norm_x [0:5], norm_y [0:5];  // 归一化坐标
reg signed [31:0] r2 [0:5], r4 [0:5], r6 [0:5]; // 径向距离
reg signed [31:0] distortion_factor [0:5];     // 畸变因子
reg signed [31:0] corrected_x [0:5], corrected_y [0:5]; // 校正后坐标
reg [10:0] src_x [0:5];  // 源像素X坐标
reg [9:0]  src_y [0:5];  // 源像素Y坐标
reg        coord_valid [0:5]; // 坐标有效标志

// =========================================================================
// 配置参数处理
// =========================================================================
always @(posedge clk_i or negedge rst_n_i) begin
    if (!rst_n_i) begin
        k1_reg <= K1_DEFAULT;
        k2_reg <= K2_DEFAULT;
        k3_reg <= K3_DEFAULT;
        fx_reg <= FX_DEFAULT;
        fy_reg <= FY_DEFAULT;
    end else begin
        k1_reg <= cfg_k1_i;
        k2_reg <= cfg_k2_i;
        k3_reg <= cfg_k3_i;
        fx_reg <= cfg_fx_i;
        fy_reg <= cfg_fy_i;
    end
end

// =========================================================================
// 像素坐标计数
// =========================================================================
reg vsync_d1, vsync_d2;
wire vsync_posedge = vsync_d1 & ~vsync_d2;

always @(posedge clk_i or negedge rst_n_i) begin
    if (!rst_n_i) begin
        pixel_x <= 0;
        pixel_y <= 0;
        vsync_d1 <= 0;
        vsync_d2 <= 0;
        line_write_ptr <= 0;
        buffer_write_index <= 0;
    end else begin
        vsync_d1 <= vsync_i;
        vsync_d2 <= vsync_d1;
        
        if (vsync_posedge) begin
            // 帧开始，重置坐标和缓冲器指针
            pixel_x <= 0;
            pixel_y <= 0;
            line_write_ptr <= 0;
            buffer_write_index <= 0;
        end else if (de_i) begin
            // 写入当前像素到行缓冲器
            line_buffer[buffer_write_index][pixel_x] <= pixel_data_i;
            
            // 更新坐标
            if (pixel_x == IMG_WIDTH - 1) begin
                pixel_x <= 0;
                if (pixel_y == IMG_HEIGHT - 1) begin
                    pixel_y <= 0;
                    buffer_write_index <= 0;
                end else begin
                    pixel_y <= pixel_y + 1;
                    // 每行结束时更新缓冲器索引（循环缓冲）
                    buffer_write_index <= (buffer_write_index == 2) ? 0 : buffer_write_index + 1;
                end
            end else begin
                pixel_x <= pixel_x + 1;
            end
        end
    end
end

// =========================================================================
// 帧计数器
// =========================================================================
always @(posedge clk_i or negedge rst_n_i) begin
    if (!rst_n_i) begin
        frame_counter <= 0;
    end else if (vsync_posedge) begin
        frame_counter <= frame_counter + 1;
    end
end

// =========================================================================
// 畸变校正计算流水线
// =========================================================================

// 流水线阶段0：输入寄存
always @(posedge clk_i or negedge rst_n_i) begin
    if (!rst_n_i) begin
        vsync_pipeline[0] <= 0;
        hsync_pipeline[0] <= 0;
        de_pipeline[0] <= 0;
        data_pipeline[0] <= 0;
        x_pipeline[0] <= 0;
        y_pipeline[0] <= 0;
        
        norm_x[0] <= 0;
        norm_y[0] <= 0;
    end else begin
        vsync_pipeline[0] <= vsync_i;
        hsync_pipeline[0] <= hsync_i;
        de_pipeline[0] <= de_i;
        data_pipeline[0] <= pixel_data_i;
        x_pipeline[0] <= pixel_x;
        y_pipeline[0] <= pixel_y;
        
        if (cfg_enable_i && de_i) begin
            // 将像素坐标转换为归一化图像坐标 (x_c, y_c)
            // x_c = (x - cx) / fx, 其中 cx = width/2 = 640
            norm_x[0] <= (($signed({1'b0, pixel_x}) - 640) << 12) / $signed(fx_reg);
            norm_y[0] <= (($signed({1'b0, pixel_y}) - 360) << 12) / $signed(fy_reg);
        end else begin
            norm_x[0] <= 0;
            norm_y[0] <= 0;
        end
    end
end

// 流水线阶段1：计算径向距离
always @(posedge clk_i or negedge rst_n_i) begin
    if (!rst_n_i) begin
        vsync_pipeline[1] <= 0;
        hsync_pipeline[1] <= 0;
        de_pipeline[1] <= 0;
        data_pipeline[1] <= 0;
        x_pipeline[1] <= 0;
        y_pipeline[1] <= 0;
        
        norm_x[1] <= 0;
        norm_y[1] <= 0;
        r2[1] <= 0;
    end else begin
        vsync_pipeline[1] <= vsync_pipeline[0];
        hsync_pipeline[1] <= hsync_pipeline[0];
        de_pipeline[1] <= de_pipeline[0];
        data_pipeline[1] <= data_pipeline[0];
        x_pipeline[1] <= x_pipeline[0];
        y_pipeline[1] <= y_pipeline[0];
        
        norm_x[1] <= norm_x[0];
        norm_y[1] <= norm_y[0];
        
        if (cfg_enable_i && de_pipeline[0]) begin
            // 计算径向距离平方 r^2 = x_c^2 + y_c^2
            r2[1] <= (norm_x[0] * norm_x[0]) >>> 12;  // Q4.12 * Q4.12 = Q8.24 -> Q4.12
        end else begin
            r2[1] <= 0;
        end
    end
end

// 流水线阶段2：计算高次项
always @(posedge clk_i or negedge rst_n_i) begin
    if (!rst_n_i) begin
        vsync_pipeline[2] <= 0;
        hsync_pipeline[2] <= 0;
        de_pipeline[2] <= 0;
        data_pipeline[2] <= 0;
        x_pipeline[2] <= 0;
        y_pipeline[2] <= 0;
        
        norm_x[2] <= 0;
        norm_y[2] <= 0;
        r2[2] <= 0;
        r4[2] <= 0;
        r6[2] <= 0;
    end else begin
        vsync_pipeline[2] <= vsync_pipeline[1];
        hsync_pipeline[2] <= hsync_pipeline[1];
        de_pipeline[2] <= de_pipeline[1];
        data_pipeline[2] <= data_pipeline[1];
        x_pipeline[2] <= x_pipeline[1];
        y_pipeline[2] <= y_pipeline[1];
        
        norm_x[2] <= norm_x[1];
        norm_y[2] <= norm_y[1];
        r2[2] <= r2[1];
        
        if (cfg_enable_i && de_pipeline[1]) begin
            r4[2] <= (r2[1] * r2[1]) >>> 12;  // r^4
            r6[2] <= (r4[2] * r2[1]) >>> 12;  // r^6
        end else begin
            r4[2] <= 0;
            r6[2] <= 0;
        end
    end
end

// 流水线阶段3：计算畸变因子
always @(posedge clk_i or negedge rst_n_i) begin
    if (!rst_n_i) begin
        vsync_pipeline[3] <= 0;
        hsync_pipeline[3] <= 0;
        de_pipeline[3] <= 0;
        data_pipeline[3] <= 0;
        x_pipeline[3] <= 0;
        y_pipeline[3] <= 0;
        
        distortion_factor[3] <= 0;
    end else begin
        vsync_pipeline[3] <= vsync_pipeline[2];
        hsync_pipeline[3] <= hsync_pipeline[2];
        de_pipeline[3] <= de_pipeline[2];
        data_pipeline[3] <= data_pipeline[2];
        x_pipeline[3] <= x_pipeline[2];
        y_pipeline[3] <= y_pipeline[2];
        
        if (cfg_enable_i && de_pipeline[2]) begin
            // 计算畸变因子：1 + k1*r^2 + k2*r^4 + k3*r^6
            // 使用Q4.12格式计算
            distortion_factor[3] <= (12'sd4096) +  // 1.0的Q4.12表示
                                  ((k1_reg * r2[2]) >>> 12) +
                                  ((k2_reg * r4[2]) >>> 12) +
                                  ((k3_reg * r6[2]) >>> 12);
        end else begin
            distortion_factor[3] <= 4096;  // 1.0
        end
    end
end

// 流水线阶段4：应用畸变校正
always @(posedge clk_i or negedge rst_n_i) begin
    if (!rst_n_i) begin
        vsync_pipeline[4] <= 0;
        hsync_pipeline[4] <= 0;
        de_pipeline[4] <= 0;
        data_pipeline[4] <= 0;
        x_pipeline[4] <= 0;
        y_pipeline[4] <= 0;
        
        corrected_x[4] <= 0;
        corrected_y[4] <= 0;
    end else begin
        vsync_pipeline[4] <= vsync_pipeline[3];
        hsync_pipeline[4] <= hsync_pipeline[3];
        de_pipeline[4] <= de_pipeline[3];
        data_pipeline[4] <= data_pipeline[3];
        x_pipeline[4] <= x_pipeline[3];
        y_pipeline[4] <= y_pipeline[3];
        
        if (cfg_enable_i && de_pipeline[3]) begin
            // 应用畸变校正：x_d = x_c * (1 + k1*r^2 + k2*r^4 + k3*r^6)
            corrected_x[4] <= (norm_x[2] * distortion_factor[3]) >>> 12;
            corrected_y[4] <= (norm_y[2] * distortion_factor[3]) >>> 12;
        end else begin
            corrected_x[4] <= 0;
            corrected_y[4] <= 0;
        end
    end
end

// 流水线阶段5：坐标转换和边界检查
always @(posedge clk_i or negedge rst_n_i) begin
    if (!rst_n_i) begin
        vsync_pipeline[5] <= 0;
        hsync_pipeline[5] <= 0;
        de_pipeline[5] <= 0;
        data_pipeline[5] <= 0;
        x_pipeline[5] <= 0;
        y_pipeline[5] <= 0;
        
        src_x[5] <= 0;
        src_y[5] <= 0;
        coord_valid[5] <= 0;
    end else begin
        vsync_pipeline[5] <= vsync_pipeline[4];
        hsync_pipeline[5] <= hsync_pipeline[4];
        de_pipeline[5] <= de_pipeline[4];
        data_pipeline[5] <= data_pipeline[4];
        x_pipeline[5] <= x_pipeline[4];
        y_pipeline[5] <= y_pipeline[4];
        
        if (cfg_enable_i && de_pipeline[4]) begin
            // 将校正后坐标转换回像素坐标：x = x_d * fx + cx
            src_x[5] <= ((corrected_x[4] * fx_reg) >>> 12) + 640;
            src_y[5] <= ((corrected_y[4] * fy_reg) >>> 12) + 360;
            
            // 边界检查
            coord_valid[5] <= (src_x[5] < IMG_WIDTH && src_y[5] < IMG_HEIGHT && 
                             src_x[5] >= 0 && src_y[5] >= 0);
        end else begin
            // 直通模式
            src_x[5] <= x_pipeline[4];
            src_y[5] <= y_pipeline[4];
            coord_valid[5] <= de_pipeline[4];
        end
    end
end

// =========================================================================
// 输出阶段 - 最近邻插值
// =========================================================================

// 从行缓冲器读取像素的函数
function [DATA_WIDTH-1:0] get_pixel_from_buffer;
    input [10:0] x;
    input [9:0]  y;
    reg [1:0] buffer_index;
    begin
        // 计算在行缓冲器中的索引（考虑3行缓冲）
        buffer_index = (y >= 2) ? (y[1:0] - 2) : (2'd2 - y[1:0]);
        get_pixel_from_buffer = line_buffer[buffer_index][x];
    end
endfunction

always @(posedge clk_i or negedge rst_n_i) begin
    if (!rst_n_i) begin
        vsync_o <= 0;
        hsync_o <= 0;
        de_o <= 0;
        pixel_data_o <= 0;
    end else begin
        vsync_o <= vsync_pipeline[5];
        hsync_o <= hsync_pipeline[5];
        de_o <= de_pipeline[5];
        
        if (cfg_enable_i && coord_valid[PIPELINE_DEPTH-2] && de_pipeline[5]) begin
            // 最近邻插值：直接取最近的整数坐标像素
            pixel_data_o <= get_pixel_from_buffer(src_x[PIPELINE_DEPTH-2], src_y[PIPELINE_DEPTH-2]);
        end else begin
            // 直通模式或无效坐标
            pixel_data_o <= data_pipeline[5];
        end
    end
end

// =========================================================================
// 输出坐标和状态
// =========================================================================
assign pixel_x_o = x_pipeline[5];
assign pixel_y_o = y_pipeline[5];
assign src_x_o = src_x[PIPELINE_DEPTH-2];
assign src_y_o = src_y[PIPELINE_DEPTH-2];
assign coord_valid_o = coord_valid[PIPELINE_DEPTH-2];
assign correction_active_o = cfg_enable_i;


endmodule