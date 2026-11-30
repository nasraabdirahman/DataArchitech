#include <jetson-utils/videoSource.h>
#include <jetson-utils/videoOutput.h>


__global__ void rgb2grayKernel(uchar4*image, uchar4* gray, int width,int height)
{
    int Row = blockIdx.y * blockDim.y + threadIdx.y;
    int Col = blockIdx.x * blockDim.x + threadIdx.x;

    if (Row < height && Col < width) {
        int i = Row * width + Col;
        float value = 0.299f *image[i].x + 0.587f *image[i].y + 0.114f * image[i].z;
        unsigned char g = (unsigned char)value;
        //write output buffer
        gray[i].x = g;
        gray[i].y = g;
        gray[i].z = g;
        gray[i].w = image[i].w;
    }
}

__global__ void reduceMax(uchar4* gray, int* output, int n)
{
    extern __shared__ int partialMax[];

    int tid = threadIdx.x;
    int start = 2 * blockIdx.x * blockDim.x;

    int i1 = start + tid;
    int i2 = start + blockDim.x + tid;
    //add
    int a = (i1 < n) ? gray[i1].x : 0;
    int b = (i2 < n) ? gray[i2].x : 0;

    partialMax[tid] = max(a, b);

    __syncthreads();

    for (int stride = blockDim.x / 2; stride > 0; stride >>= 1)
    {
        if (tid < stride)
            partialMax[tid] = max(partialMax[tid],
                                  partialMax[tid + stride]);

        __syncthreads();
    }

    if (tid == 0)
        output[blockIdx.x] = partialMax[0];
}

__global__ void reduceMin(uchar4* gray, int* output, int n)
{
    extern __shared__ int partialMin[];

    int tid = threadIdx.x;
    int start = 2 * blockIdx.x * blockDim.x;

    int i1 = start + tid;
    int i2 = start + blockDim.x + tid;

    int a = (i1 < n) ? gray[i1].x : 255;
    int b = (i2 < n) ? gray[i2].x : 255;

    partialMin[tid] = min(a, b);

    __syncthreads();

    for (int stride = blockDim.x / 2; stride > 0; stride >>= 1)
    {
        if (tid < stride) partialMin[tid] = min(partialMin[tid], partialMin[tid + stride]);

        __syncthreads();
    }
    if (tid == 0)
        output[blockIdx.x] = partialMin[0];
}

__global__ void reduceSum(uchar4* gray, int* output, int n)
{
    extern __shared__ int partialSum[];
    int tid = threadIdx.x;
    int start = 2 * blockIdx.x * blockDim.x;

    int i1 = start + tid;
    int i2 = start + blockDim.x + tid;

    int a = (i1 < n) ? gray[i1].x : 0;
    int b = (i2 < n) ? gray[i2].x : 0;

    partialSum[tid] = a + b;

    __syncthreads();

    for (int stride = blockDim.x / 2; stride > 0; stride >>= 1)
    {
        if (tid < stride)
            partialSum[tid] += partialSum[tid + stride];

        __syncthreads();
    }

    if (tid == 0)
        output[blockIdx.x] = partialSum[0];
}


int main(int argc, char** argv)
{
    videoSource* input = videoSource::Create(argc, argv, ARG_POSITION(0));
    videoOutput* output = videoOutput::Create(argc, argv, ARG_POSITION(1));

    if (!input) return 0;

    videoOutput* grayOut = videoOutput::Create("display://0");

    uchar4* grayHost = NULL;
    uchar4* grayDevice = NULL;

    // GPU arrays 
    int *d_sum = NULL, *d_min = NULL, *d_max = NULL;

    // CPU arrays
    int *h_sum = NULL, *h_min = NULL, *h_max = NULL;

    int blocks = 0;
    const int threads = 512;
    const int smemSize = threads * sizeof(int);

    while (true)
    {
        uchar4* image = NULL;
        int status = 0;

        if (!input->Capture(&image, 1000, &status))
        {
            if (status == videoSource::TIMEOUT)
                continue;

            break;
        }

        // Get image dimensions
        int width = input->GetWidth();
        int height = input->GetHeight();
        int n = width * height;

        // Allocate memory once
        if (grayHost == NULL)
        {
            cudaHostAlloc((void**)&grayHost,n * sizeof(uchar4),cudaHostAllocMapped);

            cudaHostGetDevicePointer((void**)&grayDevice, grayHost, 0);

            blocks = (n + 2 * threads - 1) / (2 * threads);

            cudaMalloc((void**)&d_sum, blocks * sizeof(int));
            cudaMalloc((void**)&d_min, blocks * sizeof(int));
            cudaMalloc((void**)&d_max, blocks * sizeof(int));

            h_sum = (int*)malloc(blocks * sizeof(int));
            h_min = (int*)malloc(blocks * sizeof(int));
            h_max = (int*)malloc(blocks * sizeof(int));
        }

        // Convert RGB image to grayscale
        dim3 DimBlock(32, 32);
        dim3 DimGrid((width + 31) / 32,(height + 31) / 32);

        rgb2grayKernel<<<DimGrid, DimBlock>>>(image, grayDevice, width, height);

        reduceSum<<<blocks, threads, smemSize>>>(grayDevice, d_sum, n);

        reduceMin<<<blocks, threads, smemSize>>>(grayDevice, d_min, n);

        reduceMax<<<blocks, threads, smemSize>>>(grayDevice, d_max, n);

        // Copy partial results from GPU to CPU
        cudaMemcpy(h_sum, d_sum,blocks * sizeof(int),cudaMemcpyDeviceToHost);

        cudaMemcpy(h_min, d_min,blocks * sizeof(int),cudaMemcpyDeviceToHost);

        cudaMemcpy(h_max, d_max,
                   blocks * sizeof(int),
                   cudaMemcpyDeviceToHost);

        // Combine partial results on CPU
        int totalSum = 0;
        int minValue = 255;
        int maxValue = 0;

        for (int i = 0; i < blocks; i++)
        {
            totalSum += h_sum[i];
            if (h_min[i] < minValue)minValue = h_min[i];
            if (h_max[i] > maxValue)maxValue = h_max[i];
        }

        // Calculate mean grayscale value
        float mean = (float)totalSum / n;

        // Show original camera image
        if (output != NULL)
        {
            output->Render(image, width, height);
            char str[256];

            sprintf(str,"Camera Viewer (%ux%u) | %0.1f FPS",width, height, output->GetFrameRate());

            output->SetStatus(str);

            if (!output->IsStreaming())
                break;
        }

        // Show grayscale image and reduction values
        if (grayOut != NULL)
        {
            grayOut->Render(grayHost, width, height);
            char str[256];
            sprintf(str,"Grayscale (%ux%u) | Min: %d | Max: %d | Mean: %.2f",width, height, minValue, maxValue, mean);
            grayOut->SetStatus(str);
            if (!grayOut->IsStreaming())
                break;
        }
    }

    cudaDeviceSynchronize();
    cudaFree(d_sum);
    cudaFree(d_min);
    cudaFree(d_max);
    free(h_sum);
    free(h_min);
    free(h_max);
    cudaFreeHost(grayHost);
    return 0;
}
